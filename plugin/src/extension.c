#include "postgres.h"
#include "options.h"
#include "aggregates.h"
#include "explain.h"
#include "ordering.h"
#include "plan.h"
#include "predicates.h"
#include "scan.h"
#include "foreign/fdwapi.h"
#include "foreign/foreign.h"
#include "commands/defrem.h"
#include "nodes/makefuncs.h"
#include "optimizer/cost.h"
#include "optimizer/pathnode.h"
#include "optimizer/planmain.h"
#include "optimizer/restrictinfo.h"
#include "parser/parsetree.h"
#include "optimizer/optimizer.h"
#include "utils/builtins.h"
#include "utils/guc.h"
#include "utils/lsyscache.h"
#include "funcapi.h"

PG_MODULE_MAGIC_EXT(.name = "pg_data_proxy", .version = "1.0.0");
PG_FUNCTION_INFO_V1(pg_data_proxy_handler);

/** Define the settings when the library loads. */
void _PG_init(void)
{
    pg_data_proxy_define_settings();
}

/** Offer aggregate paths only through an explicitly trusted aggregate callback.
 */
static void upper_paths(PlannerInfo *root, UpperRelationKind stage, RelOptInfo *input, RelOptInfo *output, void *extra)
{
    const RangeTblEntry *entry;
    const char *configured;
    bool enabled = false;
    (void)extra;

    if (stage != UPPERREL_GROUP_AGG || input->reloptkind != RELOPT_BASEREL) {
        return;
    }

    entry = rt_fetch((int)input->relid, root->parse->rtable);
    if (pg_data_proxy_pushdown_off(input, entry->relid)) {
        return;
    }

    configured = pg_data_proxy_table_option(entry->relid, "aggregation");
    if (configured == NULL || !parse_bool(configured, &enabled) || !enabled) {
        if (root->parse->hasAggs) {
            pg_data_proxy_reject(input, PROXY_REASON_AGGREGATION_OFF);
        }
        return;
    }

    pg_data_proxy_aggregate_function(pg_data_proxy_table_option(entry->relid, "aggregate_function"));
    pg_data_proxy_add_aggregate_path(root, input, entry->relid, output);
}

/**
 * Reject forced DuckDB execution before planning a scan. With the setting on,
 * a scan hung and ignored cancellation and termination. The cause is not
 * established. Every thread of the stuck backend waited on a futex.
 */
static void reject_forced_execution(void)
{
    const char *forced = GetConfigOption("duckdb.force_execution", true, false);
    bool enabled;

    if (forced != NULL && parse_bool(forced, &enabled) && enabled) {
        ereport(ERROR, (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                        errmsg("duckdb.force_execution is not supported on pg_data_proxy "
                               "foreign tables"),
                        errhint("Set duckdb.force_execution to off. The foreign table "
                                "already pushes supported work to DuckDB.")));
    }
}

/** Estimate rows from public configuration without querying caller data. */
static void relation_size(PlannerInfo *root, RelOptInfo *relation, Oid oid)
{
    const char *configured = pg_data_proxy_table_option(oid, "rows");
    double rows = PG_DATA_PROXY_DEFAULT_ROWS;
    (void)root;

    reject_forced_execution();

    if (configured != NULL && !pg_data_proxy_parse_rows(configured, &rows)) {
        ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE), errmsg("invalid public row estimate")));
    }

    relation->tuples = rows;
    relation->rows = clamp_row_est(rows);

    /* Reject an unknown unique_key column at the first plan, not only when a LIMIT needs it. */
    (void)pg_data_proxy_unique_key(oid);
}

/** Offer the ordered path when the table enables ordering and the requested sort is eligible. */
static void ordered_path(PlannerInfo *root, RelOptInfo *relation, Oid oid)
{
    Cost startup = PG_DATA_PROXY_STARTUP_COST;
    Cost total = startup + (relation->rows * cpu_tuple_cost);
    Oid function = pg_data_proxy_executor_function(pg_data_proxy_table_option(oid, "read_function"));
    TupleDesc output = NULL;
    List *keys = NIL;

    if (get_func_result_type(function, NULL, &output) == TYPEFUNC_COMPOSITE) {
        keys = pg_data_proxy_order_keys(root, relation, oid, output);
    }

    if (output != NULL) {
        FreeTupleDesc(output);
    }

    if (keys != NIL) {
        /* Charge public sort overhead without consulting source data. */
        add_path(relation, (Path *)create_foreignscan_path(
                               root, relation, NULL, relation->rows, 0, startup * PG_DATA_PROXY_SORT_COST_FACTOR,
                               total * PG_DATA_PROXY_SORT_COST_FACTOR, root->query_pathkeys, NULL, NULL, NIL, keys));
    }
}

/** Offer a read-only scan with all SQL predicates retained in PostgreSQL. */
static void relation_paths(PlannerInfo *root, RelOptInfo *relation, Oid oid)
{
    Cost startup = PG_DATA_PROXY_STARTUP_COST;
    Cost total = startup + (relation->rows * cpu_tuple_cost);
    const char *configured = pg_data_proxy_table_option(oid, "ordering");
    bool ordering = false;

    add_path(relation, (Path *)create_foreignscan_path(root, relation, NULL, relation->rows, 0, startup, total, NIL,
                                                       NULL, NULL, NIL, NIL));

    if (bms_membership(root->all_baserels) == BMS_MULTIPLE) {
        pg_data_proxy_reject(relation, PROXY_REASON_JOIN);
    }

    if (configured != NULL && !parse_bool(configured, &ordering)) {
        ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE), errmsg("invalid ordering option")));
    }

    if (root->query_pathkeys == NIL) {
        return;
    }

    if (pg_data_proxy_pushdown_off(relation, oid)) {
        return;
    }

    if (ordering) {
        ordered_path(root, relation, oid);
    } else {
        pg_data_proxy_reject(relation, PROXY_REASON_ORDERING_OFF);
    }
}

/** Add eligible candidates while retaining every local qualification. */
static ForeignScan *scan_plan(PlannerInfo *root, RelOptInfo *relation, Oid oid, ForeignPath *path, List *target_list,
                              List *clauses, Plan *outer_plan)
{
    List *values;
    List *predicates;
    List *fetch = NIL;
    (void)root;

    if (relation->reloptkind == RELOPT_UPPER_REL) {
        List *metadata = path->fdw_private;
        const List *filters = list_nth(metadata, PROXY_AGG_FILTERS);

        return make_foreignscan(target_list, NIL, 0, lsecond(filters),
                                list_make5(linitial(filters), NIL, NIL, metadata, NIL),
                                list_nth(metadata, PROXY_AGG_TLIST), NIL, outer_plan);
    }

    if (pg_data_proxy_pushdown_off(relation, oid)) {
        predicates = NIL;
        values = NIL;
    } else {
        predicates = pg_data_proxy_plan_predicates(relation, oid, clauses, &values);
        fetch = pg_data_proxy_fetch_limit((const PlannerInfo *)root, relation, oid, path->fdw_private,
                                          list_length(predicates) == list_length(clauses));
    }

    return make_foreignscan(target_list, extract_actual_clauses(clauses, false), relation->relid, values,
                            list_make5(predicates, path->fdw_private, list_copy(relation->fdw_private), NIL, fetch),
                            NIL, NIL, outer_plan);
}

/** Register the supported read-only PostgreSQL FDW callbacks. */
Datum pg_data_proxy_handler(PG_FUNCTION_ARGS)
{
    FdwRoutine *routine = makeNode(FdwRoutine);

    (void)fcinfo;

    routine->GetForeignRelSize = relation_size;
    routine->GetForeignPaths = relation_paths;
    routine->GetForeignPlan = scan_plan;
    routine->GetForeignUpperPaths = upper_paths;
    routine->BeginForeignScan = pg_data_proxy_begin_scan;
    routine->IterateForeignScan = pg_data_proxy_iterate_scan;
    routine->ReScanForeignScan = pg_data_proxy_rescan;
    routine->EndForeignScan = pg_data_proxy_end_scan;
    routine->ExplainForeignScan = pg_data_proxy_explain_scan;
    PG_RETURN_POINTER(routine);
}
