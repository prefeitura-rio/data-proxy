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
static bool aggregate_column(Node *node, RelOptInfo *input)
{
    const Var *column;

    if (!IsA(node, Var)) {
        return pg_data_proxy_reject_node(input, node);
    }

    column = castNode(Var, node);
    if ((Index)column->varno != input->relid || column->varlevelsup != 0 || column->varattno <= 0 ||
        !bms_is_empty(column->varnullingrels)) {
        return pg_data_proxy_reject(input, PROXY_REASON_EXPRESSION);
    }

    return pg_data_proxy_column_type(column) || pg_data_proxy_reject(input, PROXY_REASON_TYPE);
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

/** Reject aggregates with modifiers that change the result: levels, distinct, order, filter. Only count reaches text,
 * and it ignores the collation. */
static bool aggregate_plain(const Aggref *aggregate, RelOptInfo *input)
{
    if (aggregate->aggdistinct != NIL || aggregate->aggorder != NIL || aggregate->aggfilter != NULL ||
        aggregate->aggdirectargs != NIL || aggregate->aggvariadic) {
        return pg_data_proxy_reject(input, PROXY_REASON_AGGREGATE_MODIFIER);
    }

    return (aggregate->agglevelsup == 0 && aggregate->aggkind == AGGKIND_NORMAL &&
            aggregate->aggsplit == AGGSPLIT_SIMPLE) ||
           pg_data_proxy_reject(input, PROXY_REASON_QUERY_SHAPE);
}

/** Map the built-in aggregate function identities to protocol kinds. The type table decides which kinds each type
 * allows. */
static ProxyAggregateKind aggregate_kind(Oid function)
{
    switch (function) {
    case F_COUNT_:
    case F_COUNT_ANY:
        return PROXY_COUNT;
    case F_SUM_INT8:
    case F_SUM_NUMERIC:
        return PROXY_SUM;
    case F_AVG_INT8:
    case F_AVG_NUMERIC:
        return PROXY_AVG;
    case F_MIN_INT8:
    case F_MIN_DATE:
    case F_MIN_TIMESTAMP:
    case F_MIN_TIMESTAMPTZ:
    case F_MIN_TEXT:
    case F_MIN_NUMERIC:
        return PROXY_MIN;
    case F_MAX_INT8:
    case F_MAX_DATE:
    case F_MAX_TIMESTAMP:
    case F_MAX_TIMESTAMPTZ:
    case F_MAX_TEXT:
    case F_MAX_NUMERIC:
        return PROXY_MAX;
    default:
        return PROXY_INVALID_AGGREGATE;
    }
}

/** Name the wire type of an aggregate input column. */
static ProxyType aggregate_type(Oid type)
{
    switch (type) {
    case INT8OID:
        return PROXY_INT8;
    case UUIDOID:
        return PROXY_UUID;
    case DATEOID:
        return PROXY_DATE;
    case TIMESTAMPOID:
        return PROXY_TIMESTAMP;
    case TIMESTAMPTZOID:
        return PROXY_TIMESTAMPTZ;
    case TEXTOID:
        return PROXY_TEXT;
    case NUMERICOID:
        return PROXY_NUMERIC;
    default:
        return PROXY_BOOL;
    }
}

/** Classify the single argument as a whole row (star) or a supported column type. */
static bool aggregate_argument(const Aggref *aggregate, RelOptInfo *input, Oid table, bool *star, ProxyType *type)
{
    const TargetEntry *argument;

    if (list_length(aggregate->args) != 1) {
        return pg_data_proxy_reject(input, PROXY_REASON_EXPRESSION);
    }

    argument = linitial_node(TargetEntry, aggregate->args);
    if (argument->resjunk) {
        return pg_data_proxy_reject(input, PROXY_REASON_EXPRESSION);
    }

    if (aggregate->aggfnoid == F_COUNT_ANY && aggregate_whole_row((Node *)argument->expr, input, table)) {
        *star = true;
        return true;
    }

    if (!aggregate_column((Node *)argument->expr, input)) {
        return false;
    }

    *type = aggregate_type(castNode(Var, argument->expr)->vartype);

    return true;
}

/** Match aggregate identities and normalize safe whole-row counts to star. */
static ProxyAggregateKind aggregate_name(const Aggref *aggregate, RelOptInfo *input, Oid table, bool *star)
{
    ProxyAggregateKind function = aggregate_kind(aggregate->aggfnoid);
    ProxyType type = PROXY_UNSUPPORTED;

    *star = aggregate->aggstar;

    if (!aggregate_plain(aggregate, input)) {
        return PROXY_INVALID_AGGREGATE;
    }

    if (function == PROXY_INVALID_AGGREGATE) {
        pg_data_proxy_reject(input, PROXY_REASON_FUNCTION);
        return PROXY_INVALID_AGGREGATE;
    }

    if (*star) {
        if (aggregate->aggfnoid != F_COUNT_ || aggregate->args != NIL) {
            pg_data_proxy_reject(input, PROXY_REASON_FUNCTION);
            return PROXY_INVALID_AGGREGATE;
        }
    } else if (!aggregate_argument(aggregate, input, table, star, &type)) {
        return PROXY_INVALID_AGGREGATE;
    }

    if (!pg_data_proxy_aggregate_supported(function, type, *star)) {
        pg_data_proxy_reject(input, PROXY_REASON_FUNCTION);
        return PROXY_INVALID_AGGREGATE;
    }

    /* min and max of text compare by bytes in DuckDB, so they need a byte collation. count ignores the collation. */
    if (type == PROXY_TEXT && function != PROXY_COUNT && !pg_data_proxy_collation_exact(aggregate->inputcollid, true)) {
        pg_data_proxy_reject(input, PROXY_REASON_COLLATION);
        return PROXY_INVALID_AGGREGATE;
    }

    return function;
}

/** The lists that one aggregate path builds: keys, aggregate items and the target list. */
typedef struct AggregatePlan {
    List *groups;
    List *aggregates;
    List *tlist;
} AggregatePlan;

/** Return the equality function that a grouping key of this type must use. */
static Oid group_equality(Oid type)
{
    switch (type) {
    case INT8OID:
        return F_INT8EQ;
    case UUIDOID:
        return F_UUID_EQ;
    case DATEOID:
        return F_DATE_EQ;
    case TIMESTAMPOID:
        return F_TIMESTAMP_EQ;
    case TIMESTAMPTZOID:
        return F_TIMESTAMPTZ_EQ;
    case TEXTOID:
        return F_TEXTEQ;
    case NUMERICOID:
        return F_NUMERIC_EQ;
    default:
        return F_BOOLEQ;
    }
}

/** Accept only the supported grouping key shapes and operators. */
static bool group_key_valid(Expr *expression, RelOptInfo *input, Index reference, const Query *parse)
{
    const SortGroupClause *clause = get_sortgroupref_clause(reference, parse->groupClause);
    const Var *column;

    if (!aggregate_column((Node *)expression, input)) {
        return false;
    }

    column = castNode(Var, expression);
    if (!pg_data_proxy_collation_exact(column->varcollid, false)) {
        return pg_data_proxy_reject(input, PROXY_REASON_COLLATION);
    }

    return get_opcode(clause->eqop) == group_equality(column->vartype) ||
           pg_data_proxy_reject(input, PROXY_REASON_FUNCTION);
}

/** Collect grouping keys and their target entries, or report an unsupported key. */
static bool collect_groups(PlannerInfo *root, RelOptInfo *input, Oid table, const RelOptInfo *output,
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
                                                        pg_data_proxy_type_node(column->vartype)));
        entry = makeTargetEntry(expression, (AttrNumber)(list_length(plan->tlist) + 1), NULL, false);
        entry->ressortgroupref = reference;
        plan->tlist = lappend(plan->tlist, entry);
    }

    return true;
}

/** Describe one aggregate for the wire protocol as function, column and type. */
static List *aggregate_metadata(ProxyAggregateKind function, const Aggref *aggregate, bool star, Oid table)
{
    const Var *column = star ? NULL : castNode(Var, linitial_node(TargetEntry, aggregate->args)->expr);

    return list_make3(makeInteger((int)function),
                      makeString(column == NULL ? pstrdup("") : get_attname(table, column->varattno, false)),
                      column == NULL ? makeInteger((int)PROXY_UNSUPPORTED) : pg_data_proxy_type_node(column->vartype));
}

/** Collect aggregate items and complete the target list, or report an unsupported expression. */
static bool collect_aggregates(RelOptInfo *input, Oid table, const RelOptInfo *output, AggregatePlan *plan)
{
    ListCell *cell;

    foreach (cell, output->reltarget->exprs) {
        Expr *expression = lfirst(cell);
        const Aggref *aggregate;
        ProxyAggregateKind function;
        bool star;

        if (IsA(expression, Var)) {
            if (tlist_member(expression, plan->tlist) == NULL) {
                return pg_data_proxy_reject(input, PROXY_REASON_EXPRESSION);
            }
            continue;
        }

        if (!IsA(expression, Aggref)) {
            return pg_data_proxy_reject_node(input, (Node *)expression);
        }

        aggregate = castNode(Aggref, expression);
        function = aggregate_name(aggregate, input, table, &star);
        if (function == PROXY_INVALID_AGGREGATE) {
            return false;
        }

        if (tlist_member(expression, plan->tlist) != NULL) {
            continue;
        }

        plan->aggregates = lappend(plan->aggregates, aggregate_metadata(function, aggregate, star, table));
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

        if (intVal(lsecond(group)) != PROXY_BOOL) {
            return PG_DATA_PROXY_DEFAULT_ROWS;
        }

        rows = Min(rows * PG_DATA_PROXY_BOOLEAN_GROUP_VALUES, PG_DATA_PROXY_DEFAULT_ROWS);
    }

    return rows;
}

/** Report whether the query shape can run as one remote aggregate. */
static bool aggregate_query_supported(const PlannerInfo *root, RelOptInfo *input)
{
    const Query *parse = root->parse;

    if (parse->havingQual != NULL) {
        return pg_data_proxy_reject(input, PROXY_REASON_HAVING);
    }

    if (parse->groupingSets != NIL || parse->hasTargetSRFs || parse->hasWindowFuncs) {
        return pg_data_proxy_reject(input, PROXY_REASON_QUERY_SHAPE);
    }

    return (input->reloptkind == RELOPT_BASEREL && parse->hasAggs) || pg_data_proxy_reject(input, PROXY_REASON_JOIN);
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
        pg_data_proxy_reject(input, PROXY_REASON_LOCAL_QUALIFICATION);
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
