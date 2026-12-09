#include "postgres.h"
#include "aggregates.h"
#include "options.h"
#include "predicates.h"
#include "wire.h"
#include "catalog/pg_aggregate.h"
#include "catalog/pg_type_d.h"
#include "nodes/makefuncs.h"
#include "optimizer/optimizer.h"
#include "optimizer/pathnode.h"
#include "optimizer/tlist.h"
#include "utils/fmgroids.h"
#include "utils/lsyscache.h"

/** Accept only bare supported columns from the one aggregate input relation. */
static bool aggregate_column(Node *node, const RelOptInfo *input)
{
    const Var *column;

    if (!IsA(node, Var)) {
        return false;
    }

    column = castNode(Var, node);
    return (Index)column->varno == input->relid && column->varlevelsup == 0 && column->varattno > 0 &&
           bms_is_empty(column->varnullingrels) && !OidIsValid(column->varcollid) &&
           (column->vartype == INT8OID || column->vartype == BOOLOID);
}

/** Recognize only a non-null-extended whole row of this base relation. */
static bool aggregate_whole_row(Node *node, const RelOptInfo *input, Oid table)
{
    const Var *row;

    if (!IsA(node, Var)) {
        return false;
    }

    row = castNode(Var, node);
    return (Index)row->varno == input->relid && row->varlevelsup == 0 && row->varattno == 0 &&
           bms_is_empty(row->varnullingrels) && !OidIsValid(row->varcollid) && row->vartype == get_rel_type_id(table);
}

/** Reject aggregates with modifiers that change the result: levels, distinct, order, filter, collation. */
static bool aggregate_plain(const Aggref *aggregate)
{
    return aggregate->agglevelsup == 0 && aggregate->aggkind == AGGKIND_NORMAL &&
           aggregate->aggsplit == AGGSPLIT_SIMPLE && aggregate->aggdistinct == NIL && aggregate->aggorder == NIL &&
           aggregate->aggfilter == NULL && aggregate->aggdirectargs == NIL && !aggregate->aggvariadic &&
           !OidIsValid(aggregate->inputcollid) && !OidIsValid(aggregate->aggcollid);
}

/** Map the supported bigint aggregate function identities to protocol kinds. */
static ProxyAggregateKind aggregate_kind(Oid function)
{
    switch (function) {
    case F_COUNT_:
    case F_COUNT_ANY:
        return PROXY_COUNT;
    case F_SUM_INT8:
        return PROXY_SUM;
    case F_AVG_INT8:
        return PROXY_AVG;
    case F_MIN_INT8:
        return PROXY_MIN;
    case F_MAX_INT8:
        return PROXY_MAX;
    default:
        return PROXY_INVALID_AGGREGATE;
    }
}

/** Classify the single argument as a whole row (star) or a supported column type. */
static bool aggregate_argument(const Aggref *aggregate, const RelOptInfo *input, Oid table, bool *star, ProxyType *type)
{
    const TargetEntry *argument;

    if (list_length(aggregate->args) != 1) {
        return false;
    }

    argument = linitial_node(TargetEntry, aggregate->args);
    if (argument->resjunk) {
        return false;
    }

    if (aggregate->aggfnoid == F_COUNT_ANY && aggregate_whole_row((Node *)argument->expr, input, table)) {
        *star = true;
        return true;
    }

    if (!aggregate_column((Node *)argument->expr, input)) {
        return false;
    }

    *type = castNode(Var, argument->expr)->vartype == INT8OID ? PROXY_INT8 : PROXY_BOOL;

    return true;
}

/** Name a protocol aggregate kind. */
static const char *aggregate_kind_name(ProxyAggregateKind kind)
{
    static const char *const names[] = {"count", "sum", "avg", "min", "max"};

    return kind >= PROXY_COUNT && kind < PROXY_INVALID_AGGREGATE ? names[kind] : NULL;
}

/** Match aggregate identities and normalize safe whole-row counts to star. */
static const char *aggregate_name(const Aggref *aggregate, const RelOptInfo *input, Oid table, bool *star)
{
    ProxyAggregateKind function = aggregate_kind(aggregate->aggfnoid);
    ProxyType type = PROXY_UNSUPPORTED;

    *star = aggregate->aggstar;

    if (!aggregate_plain(aggregate) || function == PROXY_INVALID_AGGREGATE) {
        return NULL;
    }

    if (*star) {
        if (aggregate->aggfnoid != F_COUNT_ || aggregate->args != NIL) {
            return NULL;
        }
    } else if (!aggregate_argument(aggregate, input, table, star, &type)) {
        return NULL;
    }

    return pg_data_proxy_aggregate_supported(function, type, *star) ? aggregate_kind_name(function) : NULL;
}

/** Name the wire type of a supported aggregate input column. */
static const char *column_type_name(const Var *column)
{
    return column->vartype == INT8OID ? "bigint" : "boolean";
}

/** The lists that one aggregate path builds: keys, aggregate items and the target list. */
typedef struct AggregatePlan {
    List *groups;
    List *aggregates;
    List *tlist;
} AggregatePlan;

/** Accept only the supported grouping key shapes and operators. */
static bool group_key_valid(Expr *expression, const RelOptInfo *input, Index reference, const Query *parse)
{
    const SortGroupClause *clause = get_sortgroupref_clause(reference, parse->groupClause);
    const Var *column;

    if (!aggregate_column((Node *)expression, input)) {
        return false;
    }

    column = castNode(Var, expression);

    return get_opcode(clause->eqop) == (column->vartype == INT8OID ? F_INT8EQ : F_BOOLEQ);
}

/** Collect grouping keys and their target entries, or report an unsupported key. */
static bool collect_groups(PlannerInfo *root, const RelOptInfo *input, Oid table, const RelOptInfo *output,
                           AggregatePlan *plan)
{
    ListCell *cell;
    int position = 0;

    foreach (cell, output->reltarget->exprs) {
        Expr *expression = lfirst(cell);
        Index reference = get_pathtarget_sortgroupref(output->reltarget, position++);
        const Var *column;
        TargetEntry *entry;

        if (!reference || !get_sortgroupref_clause_noerr(reference, root->parse->groupClause)) {
            continue;
        }

        if (!group_key_valid(expression, input, reference, root->parse)) {
            return false;
        }

        column = castNode(Var, expression);
        plan->groups = lappend(plan->groups, list_make2(makeString(get_attname(table, column->varattno, false)),
                                                        makeString(pstrdup(column_type_name(column)))));
        entry = makeTargetEntry(expression, (AttrNumber)(list_length(plan->tlist) + 1), NULL, false);
        entry->ressortgroupref = reference;
        plan->tlist = lappend(plan->tlist, entry);
    }

    return true;
}

/** Describe one aggregate for the wire protocol as name, column and type. */
static List *aggregate_metadata(const char *name, const Aggref *aggregate, bool star, Oid table)
{
    const Var *column = star ? NULL : castNode(Var, linitial_node(TargetEntry, aggregate->args)->expr);
    const char *type = column == NULL ? "star" : column_type_name(column);

    return list_make3(makeString(pstrdup(name)),
                      makeString(column == NULL ? pstrdup("") : get_attname(table, column->varattno, false)),
                      makeString(pstrdup(type)));
}

/** Collect aggregate items and complete the target list, or report an unsupported expression. */
static bool collect_aggregates(const RelOptInfo *input, Oid table, const RelOptInfo *output, AggregatePlan *plan)
{
    ListCell *cell;

    foreach (cell, output->reltarget->exprs) {
        Expr *expression = lfirst(cell);
        const Aggref *aggregate;
        const char *name;
        bool star;

        if (IsA(expression, Var)) {
            if (tlist_member(expression, plan->tlist) == NULL) {
                return false;
            }
            continue;
        }

        if (!IsA(expression, Aggref)) {
            return false;
        }

        aggregate = castNode(Aggref, expression);
        name = aggregate_name(aggregate, input, table, &star);
        if (name == NULL) {
            return false;
        }

        if (tlist_member(expression, plan->tlist) != NULL) {
            continue;
        }

        plan->aggregates = lappend(plan->aggregates, aggregate_metadata(name, aggregate, star, table));
        plan->tlist = add_to_flat_tlist(plan->tlist, list_make1(expression));
    }

    return true;
}

/** Estimate the group count from public key cardinality: Boolean keys have at most three values. */
static double estimate_groups(const List *groups)
{
    double rows = 1;
    const ListCell *cell;

    foreach (cell, groups) {
        const List *group = lfirst(cell);

        if (strcmp(strVal(lsecond(group)), "boolean") != 0) {
            return PG_DATA_PROXY_DEFAULT_ROWS;
        }

        rows = Min(rows * PG_DATA_PROXY_BOOLEAN_GROUP_VALUES, PG_DATA_PROXY_DEFAULT_ROWS);
    }

    return rows;
}

/** Report whether the query shape can run as one remote aggregate. */
static bool aggregate_query_supported(const PlannerInfo *root, const RelOptInfo *input)
{
    const Query *parse = root->parse;

    return input->reloptkind == RELOPT_BASEREL && parse->hasAggs && parse->groupingSets == NIL &&
           parse->havingQual == NULL && !parse->hasTargetSRFs && !parse->hasWindowFuncs;
}

/** Build an upper path only when every input qualification can execute
 * remotely. */
void pg_data_proxy_add_aggregate_path(PlannerInfo *root, RelOptInfo *input, Oid table, RelOptInfo *output)
{
    List *values;
    List *predicates;
    AggregatePlan plan = {0};
    List *metadata;

    if (!aggregate_query_supported(root, input)) {
        return;
    }

    predicates = pg_data_proxy_plan_predicates(input, table, input->baserestrictinfo, &values);
    if (list_length(predicates) != list_length(input->baserestrictinfo)) {
        return;
    }

    if (!collect_groups(root, input, table, output, &plan) || !collect_aggregates(input, table, output, &plan) ||
        plan.aggregates == NIL || list_length(plan.groups) != list_length(root->parse->groupClause)) {
        return;
    }

    metadata = list_make5(makeConst(OIDOID, -1, InvalidOid, sizeof(Oid), ObjectIdGetDatum(table), false, true),
                          plan.groups, plan.aggregates, plan.tlist, list_make2(predicates, values));
    output->fdw_private = metadata;
    output->rows = estimate_groups(plan.groups);
    add_path(output, (Path *)create_foreign_upper_path(
                         root, output, output->reltarget, output->rows, 0, PG_DATA_PROXY_STARTUP_COST,
                         PG_DATA_PROXY_STARTUP_COST + (output->rows * PG_DATA_PROXY_AGGREGATE_ROW_COST), NIL, NULL, NIL,
                         metadata));
}
