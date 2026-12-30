#include "postgres.h"
#include "pg_data_proxy.h"
#include "commands/explain_format.h"
#include "fmgr.h"
#include "foreign/fdwapi.h"
#include "optimizer/cost.h"
#include "optimizer/optimizer.h"
#include "optimizer/pathnode.h"
#include "optimizer/paths.h"
#include "optimizer/planmain.h"
#include "optimizer/restrictinfo.h"
#include "utils/builtins.h"
#include "utils/guc.h"

PG_MODULE_MAGIC_EXT(.name = "pg_data_proxy", .version = "1.0.0");
PG_FUNCTION_INFO_V1(pg_data_proxy_handler);

static bool explain_requests;

/** Reject obsolete or unknown plugin settings rather than accepting custom GUC placeholders. */
void _PG_init(void)
{
    DefineCustomBoolVariable("pg_data_proxy.explain_requests",
                             "Include authorized backend requests in EXPLAIN ANALYZE.", NULL, &explain_requests, false,
                             PGC_SUSET, 0, NULL, NULL, NULL);
    MarkGUCPrefixReserved("pg_data_proxy");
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

    if (pg_data_proxy_table_option(oid, "backends") == NULL) {
        invalid_option_value("backends is required");
    }

    if (configured != NULL && !pg_data_proxy_parse_estimate(configured, &rows)) {
        invalid_option_value("invalid public row estimate");
    }

    relation->tuples = rows;
    relation->rows = clamp_row_est(rows);

    (void)pg_data_proxy_unique_key(oid);
}

// cppcheck-suppress-begin constParameterCallback
static bool parameter_member(PlannerInfo *root, RelOptInfo *relation, EquivalenceClass *equivalence,
                             EquivalenceMember *member, void *argument)
{
    (void)root;
    (void)relation;
    (void)equivalence;
    return equal(member->em_expr, argument);
}
// cppcheck-suppress-end constParameterCallback

/** Cost plain and parameterized scans from public options. PostgreSQL owns final ordering and joins. */
static void relation_paths(PlannerInfo *root, RelOptInfo *relation, Oid oid)
{
    const Cost startup = pg_data_proxy_startup_cost(oid);
    const Cost total = startup + (relation->rows * (cpu_tuple_cost + pg_data_proxy_tuple_cost));
    List *clauses = list_copy(relation->joininfo);

    foreach_ptr(Expr, expression, relation->reltarget->exprs)
    {
        if (IsA(expression, Var)) {
            clauses =
                list_concat(clauses, generate_implied_equalities_for_column(root, relation, parameter_member,
                                                                            expression, relation->lateral_referencers));
        }
    }
    add_path(relation, (Path *)create_foreignscan_path(root, relation, NULL, relation->rows, 0, startup, total, NIL,
                                                       NULL, NULL, NIL, NIL));
    foreach_node(RestrictInfo, clause, clauses)
    {
        if (pg_data_proxy_parameter_clause(relation, oid, clause)) {
            Relids outer = bms_union(clause->clause_relids, relation->lateral_relids);
            const ParamPathInfo *parameters;
            Cost parameter_cost;

            outer = bms_del_member(outer, (int)relation->relid);
            parameters = get_baserel_parampathinfo(root, relation, outer);
            parameter_cost = startup + (parameters->ppi_rows * (cpu_tuple_cost + pg_data_proxy_tuple_cost));
            add_path(relation, (Path *)create_foreignscan_path(root, relation, NULL, parameters->ppi_rows, 0, startup,
                                                               parameter_cost, NIL, outer, NULL, NIL, NIL));
        }
    }
}

/** Retain every qualification locally. PostgreSQL fixes this callback's parameter qualifiers. */
// cppcheck-suppress constParameterCallback
static ForeignScan *scan_plan(PlannerInfo *root, RelOptInfo *relation, Oid oid, ForeignPath *path, List *target_list,
                              List *clauses, Plan *outer_plan)
{
    List *values = NIL;
    List *metadata;

    if (relation->reloptkind == RELOPT_UPPER_REL) {
        return pg_data_proxy_upper_plan(relation, target_list, outer_plan);
    }
    metadata = pg_data_proxy_plan(root, relation, oid, clauses,
                                  path->path.param_info == NULL ? NULL : path->path.param_info->ppi_req_outer, &values);

    return make_foreignscan(target_list, extract_actual_clauses(clauses, false), relation->relid, values, metadata, NIL,
                            NIL, outer_plan);
}

/** Explain only public plan-time placement. Ordinary EXPLAIN never invokes a backend. */
static void explain_scan(ForeignScanState *node, struct ExplainState *explain)
{
    const ForeignScan *scan = castNode(ForeignScan, node->ss.ps.plan);
    const List *metadata = scan->fdw_private;

    ExplainPropertyText("pg_data_proxy aggregation",
                        list_length(metadata) > PROXY_AGG_SPEC ? "backend exact" : "PostgreSQL-local", explain);
    ExplainPropertyInteger("pg_data_proxy ordering keys", NULL,
                           metadata == NIL ? 0 : list_length(list_nth(metadata, PROXY_ORDER)), explain);
    ExplainPropertyInteger("pg_data_proxy predicate candidates", NULL,
                           metadata == NIL ? 0 : list_length(list_nth(metadata, PROXY_PREDICATES)), explain);
    ExplainPropertyText("pg_data_proxy execution", "owner backend SPI", explain);
    ExplainPropertyText("pg_data_proxy predicates",
                        metadata != NIL && list_nth(metadata, PROXY_PREDICATES) != NIL
                            ? "backend exact, PostgreSQL recheck"
                            : "PostgreSQL-local",
                        explain);
    pg_data_proxy_explain_backends(node, explain);
}

/** Aggregation belongs to one backend only. PostgreSQL retains all other upper operations. */
static void upper_paths(PlannerInfo *root, UpperRelationKind stage, RelOptInfo *input, RelOptInfo *output, void *extra)
{
    (void)extra;
    if (stage == UPPERREL_GROUP_AGG) {
        pg_data_proxy_upper_path(input, root, output);
    }
}

/** Register the read-only PostgreSQL FDW callbacks. */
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
    routine->ExplainForeignScan = explain_scan;
    PG_RETURN_POINTER(routine);
}
