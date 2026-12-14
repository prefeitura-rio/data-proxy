#include "postgres.h"
#include "pg_data_proxy.h"
#include "commands/explain_format.h"
#include "fmgr.h"
#include "foreign/fdwapi.h"
#include "optimizer/cost.h"
#include "optimizer/optimizer.h"
#include "optimizer/pathnode.h"
#include "optimizer/planmain.h"
#include "optimizer/restrictinfo.h"
#include "utils/builtins.h"
#include "utils/guc.h"

PG_MODULE_MAGIC_EXT(.name = "pg_data_proxy", .version = "1.0.0");
PG_FUNCTION_INFO_V1(pg_data_proxy_handler);

/** Reject obsolete or unknown plugin settings rather than accepting custom GUC placeholders. */
void _PG_init(void)
{
    MarkGUCPrefixReserved("pg_data_proxy");
}

/** Forced DuckDB execution cannot safely nest this FDW's owner-controlled SPI scans. */
static void reject_forced_execution(void)
{
    const char *forced = GetConfigOption("duckdb.force_execution", true, false);
    bool enabled;

    if (forced != NULL && parse_bool(forced, &enabled) && enabled) {
        ereport(ERROR, (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                        errmsg("duckdb.force_execution is not supported on pg_data_proxy foreign tables"),
                        errhint("Set duckdb.force_execution to off.")));
    }
}

/** Reject invalid public options without consulting private execution metadata. */
static pg_noreturn void invalid_option_value(const char *message)
{
    ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE), errmsg("%s", message)));
}

/** Estimate rows from public configuration without querying claims, policy or source data. */
static void relation_size(PlannerInfo *root, RelOptInfo *relation, Oid oid)
{
    const char *configured = pg_data_proxy_table_option(oid, "rows");
    double rows = PG_DATA_PROXY_DEFAULT_ROWS;
    (void)root;

    reject_forced_execution();
    if (pg_data_proxy_table_option(oid, "backends") == NULL) {
        invalid_option_value("backends is required");
    }
    if (configured != NULL && !pg_data_proxy_parse_rows(configured, &rows)) {
        invalid_option_value("invalid public row estimate");
    }
    relation->tuples = rows;
    relation->rows = clamp_row_est(rows);
    (void)pg_data_proxy_unique_key(oid);
}

/** Offer one plain scan. PostgreSQL owns ordering, limits, joins and aggregates. */
static void relation_paths(PlannerInfo *root, RelOptInfo *relation, Oid oid)
{
    const Cost startup = PG_DATA_PROXY_STARTUP_COST;
    const Cost total = startup + (relation->rows * cpu_tuple_cost);
    (void)oid;

    add_path(relation, (Path *)create_foreignscan_path(root, relation, NULL, relation->rows, 0, startup, total, NIL,
                                                       NULL, NULL, NIL, NIL));
}

/** Retain every qualification locally. PostgreSQL fixes this callback's parameter qualifiers. */
// cppcheck-suppress constParameterCallback
static ForeignScan *scan_plan(PlannerInfo *root, RelOptInfo *relation, Oid oid, ForeignPath *path, List *target_list,
                              List *clauses, Plan *outer_plan)
{
    (void)root;
    (void)oid;
    (void)path;

    return make_foreignscan(target_list, extract_actual_clauses(clauses, false), relation->relid, NIL, NIL, NIL, NIL,
                            outer_plan);
}

/** Explain only public plan-time placement. Ordinary EXPLAIN never invokes a backend. */
static void explain_scan(ForeignScanState *node, struct ExplainState *explain)
{
    (void)node;

    ExplainPropertyText("pg_data_proxy aggregation", "PostgreSQL-local", explain);
    ExplainPropertyInteger("pg_data_proxy ordering keys", NULL, 0, explain);
    ExplainPropertyInteger("pg_data_proxy predicate candidates", NULL, 0, explain);
    ExplainPropertyText("pg_data_proxy execution", "owner backend SPI", explain);
    ExplainPropertyText("pg_data_proxy predicates", "PostgreSQL-local", explain);
}

/** Register the read-only PostgreSQL FDW callbacks. */
Datum pg_data_proxy_handler(PG_FUNCTION_ARGS)
{
    FdwRoutine *routine = makeNode(FdwRoutine);

    (void)fcinfo;
    routine->GetForeignRelSize = relation_size;
    routine->GetForeignPaths = relation_paths;
    routine->GetForeignPlan = scan_plan;
    routine->BeginForeignScan = pg_data_proxy_begin_scan;
    routine->IterateForeignScan = pg_data_proxy_iterate_scan;
    routine->ReScanForeignScan = pg_data_proxy_rescan;
    routine->EndForeignScan = pg_data_proxy_end_scan;
    routine->ExplainForeignScan = explain_scan;
    PG_RETURN_POINTER(routine);
}
