#include "postgres.h"
#include "pg_data_proxy.h"
#include "access/transam.h"
#include "access/stratnum.h"
#include "catalog/namespace.h"
#include "catalog/pg_namespace_d.h"
#include "catalog/pg_type_d.h"
#include "lib/stringinfo.h"
#include "nodes/makefuncs.h"
#include "nodes/nodeFuncs.h"
#include "optimizer/cost.h"
#include "optimizer/optimizer.h"
#include "optimizer/pathnode.h"
#include "optimizer/planmain.h"
#include "optimizer/tlist.h"
#include "parser/parsetree.h"
#include "utils/builtins.h"
#include "utils/json.h"
#include "utils/lsyscache.h"
#include "utils/pg_locale.h"
#include "utils/typcache.h"

/** An upper scan has one request and one exact result descriptor, independent of the caller's policy. */
typedef struct UpperPlan {
    Oid table;
    const RelOptInfo *input;
    List *capabilities;
    List *tlist;
    List *empty;
    StringInfoData groups;
    StringInfoData measures;
    StringInfoData columns;
    int group_count;
} UpperPlan;

/** Source columns must retain the same representation and grouping equality as PostgreSQL. */
static const Var *upper_column(Node *node, const UpperPlan *plan)
{
    const Var *column;

    if (!IsA(node, Var)) {
        return NULL;
    }
    column = castNode(Var, node);
    if ((Index)column->varno != plan->input->relid || column->varlevelsup != 0 || column->varattno <= 0 ||
        !bms_is_empty(column->varnullingrels) || !pg_data_proxy_column_exact(plan->table, column)) {
        return NULL;
    }
    if (OidIsValid(column->varcollid)) {
        const struct pg_locale_struct *locale = pg_newlocale_from_collation(column->varcollid);

        if (!locale->deterministic || !locale->collate_is_c) {
            return NULL;
        }
    }
    return column;
}

/** Bind result aliases once, so SQL handlers and the backend adapter share the same record contract. */
static const char *upper_output(UpperPlan *plan, Expr *expression)
{
    const int position = list_length(plan->tlist);
    const char *name = psprintf("c%d", position);
    TargetEntry *entry = makeTargetEntry(expression, (AttrNumber)(position + 1), pstrdup(name), false);

    if (position != 0) {
        appendStringInfoChar(&plan->columns, ',');
    }
    appendStringInfoString(&plan->columns, "{\"name\":");
    escape_json(&plan->columns, name);
    appendStringInfoString(&plan->columns, ",\"type\":");
    escape_json(&plan->columns, format_type_with_typemod(exprType((Node *)expression), exprTypmod((Node *)expression)));
    appendStringInfoChar(&plan->columns, '}');
    plan->tlist = lappend(plan->tlist, entry);
    return name;
}

/** Accept only the built-in aggregates without modifiers or partial aggregation. */
static const char *upper_function(const Aggref *aggregate, const UpperPlan *plan)
{
    const char *name;

    if (aggregate->aggfnoid >= FirstGenbkiObjectId || get_func_namespace(aggregate->aggfnoid) != PG_CATALOG_NAMESPACE ||
        aggregate->aggdistinct != NIL || aggregate->aggorder != NIL || aggregate->aggfilter != NULL ||
        aggregate->aggdirectargs != NIL || aggregate->agglevelsup != 0 || aggregate->aggsplit != AGGSPLIT_SIMPLE ||
        aggregate->aggvariadic || aggregate->aggkind != 'n') {
        return NULL;
    }
    name = get_func_name(aggregate->aggfnoid);
    return pg_data_proxy_capable(plan->capabilities, "aggregates", NULL, name) ? name : NULL;
}

/** Date, text and boolean arithmetic are not numeric aggregates even if a backend declares their function name. */
static bool upper_argument(const char *function, const Var *column, const Aggref *aggregate)
{
    if (strcmp(function, "count") == 0) {
        return aggregate->aggstar || column != NULL;
    }
    if (column == NULL) {
        return false;
    }
    if (strcmp(function, "sum") == 0 || strcmp(function, "avg") == 0) {
        return column->vartype == INT8OID || column->vartype == NUMERICOID;
    }
    return strcmp(function, "min") == 0 || strcmp(function, "max") == 0;
}

/** Average travels as an exact aggregate. The backend adapter alone handles its sum/count carriers. */
static bool upper_measure(UpperPlan *plan, Expr *expression)
{
    const Aggref *aggregate;
    const Var *column = NULL;
    const char *function;
    const char *output;

    if (!IsA(expression, Aggref)) {
        return false;
    }
    aggregate = castNode(Aggref, expression);
    function = upper_function(aggregate, plan);
    if (function == NULL) {
        return false;
    }
    if (!aggregate->aggstar && list_length(aggregate->args) == 1) {
        column = upper_column((Node *)linitial_node(TargetEntry, aggregate->args)->expr, plan);
    }
    if (!upper_argument(function, column, aggregate)) {
        return false;
    }
    output = upper_output(plan, expression);
    if (plan->measures.len != 0) {
        appendStringInfoChar(&plan->measures, ',');
    }
    appendStringInfoString(&plan->measures, "{\"function\":");
    escape_json(&plan->measures, function);
    appendStringInfoString(&plan->measures, ",\"column\":");
    escape_json(&plan->measures, column == NULL ? "" : get_attname(plan->table, column->varattno, false));
    appendStringInfoString(&plan->measures, ",\"output\":");
    escape_json(&plan->measures, output);
    appendStringInfoChar(&plan->measures, '}');
    plan->empty = lappend(plan->empty, makeBoolean(strcmp(function, "count") == 0));
    return true;
}

/** A group needs PostgreSQL's ordinary equality, not a custom operator with the same spelling. */
static bool upper_group(UpperPlan *plan, Expr *expression, const SortGroupClause *group)
{
    const Var *column = upper_column((Node *)expression, plan);
    const char *output;

    if (column == NULL || group->eqop != lookup_type_cache(column->vartype, TYPECACHE_EQ_OPR)->eq_opr) {
        return false;
    }
    output = upper_output(plan, expression);
    if (plan->group_count != 0) {
        appendStringInfoChar(&plan->groups, ',');
    }
    appendStringInfoString(&plan->groups, "{\"column\":");
    escape_json(&plan->groups, get_attname(plan->table, column->varattno, false));
    appendStringInfoString(&plan->groups, ",\"output\":");
    escape_json(&plan->groups, output);
    appendStringInfoChar(&plan->groups, '}');
    plan->group_count++;
    llast_node(TargetEntry, plan->tlist)->ressortgroupref = group->tleSortGroupRef;
    return true;
}

/** A backend set with more than one handler cannot supply one aggregate result. */
static bool one_backend(Oid table)
{
    char *entries = pstrdup(pg_data_proxy_table_option(table, "backends"));
    char *cursor = NULL;
    char *entry = strtok_r(entries, ",", &cursor);
    const char *first = NULL;

    while (entry != NULL) {
        entry[strcspn(entry, ":")] = '\0';
        if (first != NULL && strcmp(first, entry) != 0) {
            return false;
        }
        first = entry;
        entry = strtok_r(NULL, ",", &cursor);
    }
    return first != NULL;
}

/** Reject query shapes whose local operation could change aggregate inputs or require a partial result. */
static bool upper_query(const PlannerInfo *root, const RelOptInfo *input)
{
    const Query *query = root->parse;

    return input->reloptkind == RELOPT_BASEREL && query->hasAggs && query->groupingSets == NIL &&
           query->havingQual == NULL && !query->hasWindowFuncs && !query->hasTargetSRFs && query->rowMarks == NIL &&
           bms_membership(root->all_baserels) == BMS_SINGLETON;
}

/** Collect the actual upper target, including resjunk grouping keys that later sorts need. */
static bool upper_targets(PlannerInfo *root, const RelOptInfo *output, UpperPlan *plan)
{
    int position = 0;

    foreach_ptr(Expr, expression, output->reltarget->exprs)
    {
        const Index reference = get_pathtarget_sortgroupref(output->reltarget, position++);
        const SortGroupClause *group = get_sortgroupref_clause_noerr(reference, root->parse->groupClause);

        if (group != NULL) {
            if (!upper_group(plan, expression, group)) {
                return false;
            }
        } else if (!upper_measure(plan, expression)) {
            return false;
        }
    }
    return plan->measures.len != 0 && plan->group_count == list_length(root->parse->groupClause);
}

/** Aggregate outputs retain exact ordering, except AVG whose exact division occurs after backend execution. */
static const char *upper_order_type(Expr *expression)
{
    if (IsA(expression, Var)) {
        return pg_data_proxy_column_type(castNode(Var, expression));
    }
    if (IsA(expression, Aggref)) {
        const Aggref *aggregate = castNode(Aggref, expression);

        if (strcmp(get_func_name(aggregate->aggfnoid), "avg") == 0) {
            return NULL;
        }
        if (aggregate->aggtype == NUMERICOID) {
            return "numeric";
        }
        if (aggregate->aggtype == INT8OID) {
            return "bigint";
        }
        return format_type_be(aggregate->aggtype);
    }
    return NULL;
}

/** Complete group keys form a total order. PostgreSQL still performs its own final sort and limit. */
static List *upper_order(const PlannerInfo *root, const UpperPlan *plan)
{
    List *order = NIL;
    Bitmapset *groups = NULL;

    foreach_node(SortGroupClause, sort, root->parse->sortClause)
    {
        Expr *expression = (Expr *)get_sortgroupclause_expr(sort, root->parse->targetList);
        const TargetEntry *entry = tlist_member(expression, plan->tlist);
        const char *type = upper_order_type(expression);
        const TypeCacheEntry *cache = lookup_type_cache(exprType((Node *)expression), TYPECACHE_BTREE_OPFAMILY);
        const int strategy = get_op_opfamily_strategy(sort->sortop, cache->btree_opf);

        if (entry == NULL || type == NULL || sort->sortop >= FirstGenbkiObjectId ||
            (strategy != BTLessStrategyNumber && strategy != BTGreaterStrategyNumber) ||
            !pg_data_proxy_capable(plan->capabilities, "order", type, "C")) {
            return NIL;
        }
        if (entry->ressortgroupref != 0) {
            groups = bms_add_member(groups, entry->resno);
        }
        order = lappend(order,
                        list_make4(makeString(pstrdup(entry->resname)), makeString(pstrdup(type)),
                                   makeInteger(strategy == BTGreaterStrategyNumber), makeInteger(sort->nulls_first)));
    }
    return bms_num_members(groups) == plan->group_count ? order : NIL;
}

/** Offer one owner-authorized upper scan only when every input predicate is exact on the sole backend. */
void pg_data_proxy_upper_path(RelOptInfo *input, PlannerInfo *root, RelOptInfo *output)
{
    UpperPlan plan = {0};
    List *values;
    List *metadata;
    const char *spec;
    double rows;
    enum { GROUP_REDUCTION = 10 };

    if (!upper_query(root, input)) {
        return;
    }
    plan.table = root->simple_rte_array[input->relid]->relid;
    if (!one_backend(plan.table)) {
        return;
    }
    plan.input = input;
    plan.capabilities = pg_data_proxy_capabilities(plan.table);
    metadata = pg_data_proxy_plan(root, input, plan.table, input->baserestrictinfo, NULL, &values);
    if (list_length(list_nth(metadata, PROXY_PREDICATES)) != list_length(input->baserestrictinfo)) {
        return;
    }
    initStringInfo(&plan.groups);
    initStringInfo(&plan.measures);
    initStringInfo(&plan.columns);
    if (!upper_targets(root, output, &plan)) {
        return;
    }
    list_nth_cell(metadata, PROXY_ORDER)->ptr_value = upper_order(root, &plan);
    if (list_nth(metadata, PROXY_ORDER) != NIL && root->parse->distinctClause == NIL &&
        pg_data_proxy_capable(plan.capabilities, "limit", NULL, NULL)) {
        list_nth_cell(metadata, PROXY_LIMIT)->ptr_value = pg_data_proxy_constant_limit(root->parse);
    }
    spec =
        psprintf("{\"operation\":\"aggregate\",\"aggregate\":{\"group_by\":[%s],\"measures\":[%s]},\"columns\":[%s]}",
                 plan.groups.data, plan.measures.data, plan.columns.data);
    metadata = lappend(metadata, makeString(pstrdup(spec)));
    metadata =
        lappend(metadata, makeConst(OIDOID, -1, InvalidOid, sizeof(Oid), ObjectIdGetDatum(plan.table), false, true));
    metadata = lappend(metadata, plan.group_count == 0 ? plan.empty : NIL);
    output->fdw_private = list_make3(metadata, values, plan.tlist);
    rows = plan.group_count == 0 ? 1 : clamp_row_est(input->rows / (double)GROUP_REDUCTION);
    add_path(output, (Path *)create_foreign_upper_path(root, output, output->reltarget, rows, 0,
                                                       pg_data_proxy_startup_cost(plan.table),
                                                       (double)pg_data_proxy_startup_cost(plan.table) +
                                                           (rows * (cpu_tuple_cost + pg_data_proxy_tuple_cost)),
                                                       NIL, NULL, NIL, NIL));
}

/** Upper rows describe aggregates, so PostgreSQL cannot apply base-row rechecks after aggregation. */
ForeignScan *pg_data_proxy_upper_plan(const RelOptInfo *relation, List *target_list, Plan *outer_plan)
{
    const List *metadata = relation->fdw_private;

    return make_foreignscan(target_list, NIL, 0, lsecond(metadata), linitial(metadata), lthird(metadata), NIL,
                            outer_plan);
}
