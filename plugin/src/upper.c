#include "postgres.h"
#include "pg_data_proxy.h"
#include "access/transam.h"
#include "access/stratnum.h"
#include "catalog/namespace.h"
#include "catalog/pg_namespace_d.h"
#include "catalog/pg_aggregate.h"
#include "utils/syscache.h"
#include "utils/fmgroids.h"
#include "catalog/pg_type_d.h"
#include "nodes/makefuncs.h"
#include "nodes/nodeFuncs.h"
#include "optimizer/cost.h"
#include "optimizer/optimizer.h"
#include "optimizer/pathnode.h"
#include "optimizer/planmain.h"
#include "optimizer/tlist.h"
#include "parser/parsetree.h"
#include "utils/builtins.h"
#include "utils/acl.h"
#include "catalog/pg_proc.h"
#include "utils/lsyscache.h"
#include "utils/pg_locale.h"
#include "utils/typcache.h"

/** An upper scan has one request and one exact result descriptor, independent of the caller's policy. */
typedef struct ProxyUpperPlan {
    Oid table;
    const RelOptInfo *input;
    List *capabilities;
    List *tlist;
    List *empty;
    JsonbParseState *groups;
    JsonbParseState *measures;
    JsonbParseState *columns;
    int group_count;
} ProxyUpperPlan;

/** Bind result aliases once, so SQL handlers and the backend adapter share the same record contract. */
static const char *upper_output(ProxyUpperPlan *plan, Expr *expression)
{
    const int position = list_length(plan->tlist);
    const char *name = psprintf("c%d", position);
    TargetEntry *entry = makeTargetEntry(expression, (AttrNumber)(position + 1), pstrdup(name), false);

    pushJsonbValue(&plan->columns, WJB_BEGIN_OBJECT, NULL);
    pg_data_proxy_json_string(&plan->columns, "name", name);
    pg_data_proxy_json_string(&plan->columns, "type",
                              format_type_with_typemod(exprType((Node *)expression), exprTypmod((Node *)expression)));
    pushJsonbValue(&plan->columns, WJB_END_OBJECT, NULL);
    plan->tlist = lappend(plan->tlist, entry);
    return name;
}

static bool upper_owned(Oid function)
{
    HeapTuple tuple = SearchSysCache1(PROCOID, ObjectIdGetDatum(function));
    const bool owned = HeapTupleIsValid(tuple) && ((Form_pg_proc)GETSTRUCT(tuple))->proowner == pg_data_proxy_owner();

    if (HeapTupleIsValid(tuple)) {
        ReleaseSysCache(tuple);
    }
    return owned;
}

/** Accept built-in and owner-controlled aggregates without modifiers or partial aggregation. */
static const char *upper_function(const Aggref *aggregate, const ProxyUpperPlan *plan)
{
    const char *name;

    if ((aggregate->aggfnoid < FirstGenbkiObjectId ? get_func_namespace(aggregate->aggfnoid) != PG_CATALOG_NAMESPACE
                                                   : !upper_owned(aggregate->aggfnoid)) ||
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
    if (aggregate->aggfnoid >= FirstGenbkiObjectId) {
        return true;
    }
    if (strcmp(function, "sum") == 0 || strcmp(function, "avg") == 0) {
        return column->vartype == INT8OID || column->vartype == NUMERICOID;
    }
    return strcmp(function, "min") == 0 || strcmp(function, "max") == 0;
}

static Const *upper_empty(const Aggref *aggregate)
{
    HeapTuple tuple = SearchSysCache1(AGGFNOID, ObjectIdGetDatum(aggregate->aggfnoid));
    const FormData_pg_aggregate *entry;
    Const *empty = makeNullConst(aggregate->aggtype, -1, aggregate->aggcollid);
    bool isnull;
    Datum initial;

    if (!HeapTupleIsValid(tuple)) {
        elog(ERROR, "cache lookup failed for aggregate %u", aggregate->aggfnoid);
    }
    entry = (Form_pg_aggregate)GETSTRUCT(tuple);
    initial = SysCacheGetAttr(AGGFNOID, tuple, Anum_pg_aggregate_agginitval, &isnull);

    if (!isnull && !OidIsValid(entry->aggfinalfn) && entry->aggtranstype == aggregate->aggtype) {
        Oid input;
        Oid parameter;
        getTypeInputInfo(aggregate->aggtype, &input, &parameter);
        empty->constvalue = OidInputFunctionCall(input, TextDatumGetCString(initial), parameter, -1);
        empty->constisnull = false;
    }
    ReleaseSysCache(tuple);
    return empty;
}

/** Average travels as an exact aggregate. The backend adapter alone handles its sum/count carriers. */
static bool upper_measure(ProxyUpperPlan *plan, Expr *expression)
{
    const Aggref *aggregate;
    const Var *column = NULL;
    const char *function;
    const char *output;
    ListCell *cell;

    if (!IsA(expression, Aggref)) {
        return false;
    }
    aggregate = castNode(Aggref, expression);
    function = upper_function(aggregate, plan);
    if (function == NULL) {
        return false;
    }
    if (!aggregate->aggstar && aggregate->args != NIL) {
        column = pg_data_proxy_scan_column((Node *)linitial_node(TargetEntry, aggregate->args)->expr, plan->input,
                                           plan->table, plan->capabilities);
    }
    if (!upper_argument(function, column, aggregate)) {
        return false;
    }
    if (aggregate->aggfnoid >= FirstGenbkiObjectId) {
        for_each_from(cell, aggregate->args, 1)
        {
            const TargetEntry *argument = lfirst_node(TargetEntry, cell);
            if (!IsA(argument->expr, Const) || castNode(Const, argument->expr)->constisnull) {
                return false;
            }
        }
    }
    output = upper_output(plan, expression);
    pushJsonbValue(&plan->measures, WJB_BEGIN_OBJECT, NULL);
    pg_data_proxy_json_string(&plan->measures, "function", function);
    pg_data_proxy_json_string(&plan->measures, "column",
                              column == NULL ? "" : get_attname(plan->table, column->varattno, false));
    pg_data_proxy_json_string(&plan->measures, "output", output);
    if (aggregate->aggfnoid >= FirstGenbkiObjectId) {
        pg_data_proxy_json_key(&plan->measures, "arguments");
        pushJsonbValue(&plan->measures, WJB_BEGIN_ARRAY, NULL);
        for_each_from(cell, aggregate->args, 1)
        {
            const Const *argument = castNode(Const, lfirst_node(TargetEntry, cell)->expr);
            Oid output_function;
            bool variable;
            getTypeOutputInfo(argument->consttype, &output_function, &variable);
            pg_data_proxy_json_string(&plan->measures, NULL,
                                      OidOutputFunctionCall(output_function, argument->constvalue));
        }
        pushJsonbValue(&plan->measures, WJB_END_ARRAY, NULL);
    }
    pushJsonbValue(&plan->measures, WJB_END_OBJECT, NULL);
    plan->empty = lappend(plan->empty, upper_empty(aggregate));
    return true;
}

/** A group needs PostgreSQL's ordinary equality, not a custom operator with the same spelling. */
static bool upper_group(ProxyUpperPlan *plan, Expr *expression, const SortGroupClause *group)
{
    const Var *column = pg_data_proxy_scan_column((Node *)expression, plan->input, plan->table, plan->capabilities);
    const char *output;

    if (column == NULL || group->eqop != lookup_type_cache(column->vartype, TYPECACHE_EQ_OPR)->eq_opr) {
        return false;
    }
    output = upper_output(plan, expression);
    pushJsonbValue(&plan->groups, WJB_BEGIN_OBJECT, NULL);
    pg_data_proxy_json_string(&plan->groups, "column", get_attname(plan->table, column->varattno, false));
    pg_data_proxy_json_string(&plan->groups, "output", output);
    pushJsonbValue(&plan->groups, WJB_END_OBJECT, NULL);
    plan->group_count++;
    llast_node(TargetEntry, plan->tlist)->ressortgroupref = group->tleSortGroupRef;
    return true;
}

/** A backend set with more than one handler cannot supply one aggregate result. */
static bool one_backend(Oid table)
{
    const char *first = NULL;

    foreach_ptr(const char, entry, pg_data_proxy_backend_names(table))
    {
        if (first != NULL && strcmp(first, entry) != 0) {
            return false;
        }
        first = entry;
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
static bool upper_targets(PlannerInfo *root, const RelOptInfo *output, ProxyUpperPlan *plan)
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
    return plan->empty != NIL && plan->group_count == list_length(root->parse->groupClause);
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
static List *upper_order(const PlannerInfo *root, const ProxyUpperPlan *plan)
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
        order = lappend(order, pg_data_proxy_order_key(entry->resname, type, strategy == BTGreaterStrategyNumber,
                                                       sort->nulls_first));
    }
    return bms_num_members(groups) == plan->group_count ? order : NIL;
}

/** Offer one owner-authorized upper scan only when every input predicate is exact on the sole backend. */
void pg_data_proxy_upper_path(RelOptInfo *input, PlannerInfo *root, RelOptInfo *output)
{
    ProxyUpperPlan plan = {0};
    List *values;
    List *metadata;
    JsonbParseState *request = NULL;
    const Jsonb *spec;
    double rows;
    Cost startup;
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
    metadata = pg_data_proxy_plan(root, input, plan.table, input->baserestrictinfo, NULL, plan.capabilities, &values);
    if (list_length(list_nth(metadata, PROXY_PREDICATES)) != list_length(input->baserestrictinfo)) {
        return;
    }
    pushJsonbValue(&plan.groups, WJB_BEGIN_ARRAY, NULL);
    pushJsonbValue(&plan.measures, WJB_BEGIN_ARRAY, NULL);
    pushJsonbValue(&plan.columns, WJB_BEGIN_ARRAY, NULL);
    if (!upper_targets(root, output, &plan)) {
        return;
    }
    list_nth_cell(metadata, PROXY_ORDER)->ptr_value = upper_order(root, &plan);
    if (list_nth(metadata, PROXY_ORDER) != NIL && root->parse->distinctClause == NIL &&
        pg_data_proxy_capable(plan.capabilities, "limit", NULL, NULL)) {
        list_nth_cell(metadata, PROXY_LIMIT)->ptr_value = pg_data_proxy_constant_limit(root->parse);
    }
    pushJsonbValue(&request, WJB_BEGIN_OBJECT, NULL);
    pg_data_proxy_json_key(&request, "aggregate");
    pushJsonbValue(&request, WJB_BEGIN_OBJECT, NULL);
    pg_data_proxy_json_key(&request, "group_by");
    pushJsonbValue(&request, WJB_VALUE, pushJsonbValue(&plan.groups, WJB_END_ARRAY, NULL));
    pg_data_proxy_json_key(&request, "measures");
    pushJsonbValue(&request, WJB_VALUE, pushJsonbValue(&plan.measures, WJB_END_ARRAY, NULL));
    pushJsonbValue(&request, WJB_END_OBJECT, NULL);
    pg_data_proxy_json_key(&request, "columns");
    pushJsonbValue(&request, WJB_VALUE, pushJsonbValue(&plan.columns, WJB_END_ARRAY, NULL));
    spec = JsonbValueToJsonb(pushJsonbValue(&request, WJB_END_OBJECT, NULL));
    metadata = lappend(metadata, makeConst(JSONBOID, -1, InvalidOid, -1, JsonbPGetDatum(spec), false, false));
    metadata =
        lappend(metadata, makeConst(OIDOID, -1, InvalidOid, sizeof(Oid), ObjectIdGetDatum(plan.table), false, true));
    metadata = lappend(metadata, plan.group_count == 0 ? plan.empty : NIL);
    output->fdw_private = list_make3(metadata, values, plan.tlist);
    rows = plan.group_count == 0 ? 1 : clamp_row_est(input->rows / (double)GROUP_REDUCTION);
    startup = pg_data_proxy_startup_cost(plan.table);
    add_path(output, (Path *)create_foreign_upper_path(root, output, output->reltarget, rows, 0, startup,
                                                       startup + (rows * (cpu_tuple_cost + pg_data_proxy_tuple_cost)),
                                                       NIL, NULL, NIL, NIL));
}

/** Upper rows describe aggregates, so PostgreSQL cannot apply base-row rechecks after aggregation. */
ForeignScan *pg_data_proxy_upper_plan(const RelOptInfo *relation, List *target_list, Plan *outer_plan)
{
    const List *metadata = relation->fdw_private;

    return make_foreignscan(target_list, NIL, 0, lsecond(metadata), linitial(metadata), lthird(metadata), NIL,
                            outer_plan);
}
