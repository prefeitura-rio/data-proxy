#ifndef PG_DATA_PROXY_H
#define PG_DATA_PROXY_H

#include "postgres.h"
#include "access/tupdesc.h"
#include "nodes/execnodes.h"
#include "nodes/pathnodes.h"
#include "utils/jsonb.h"
#include "utils/array.h"
#include "utils/tuplestore.h"

struct ExplainState;

extern const Cost pg_data_proxy_tuple_cost;

enum { PG_DATA_PROXY_DEFAULT_ROWS = 1000, PG_DATA_PROXY_STARTUP_COST = 4300, PG_DATA_PROXY_FETCH_ROWS = 1024 };

/** One authorized scan request and its PostgreSQL result contract. The caller owns the output tuplestore. */
typedef struct ProxyBackendCall {
    const char *name;
    Jsonb *request;
    TupleDesc descriptor;
    Tuplestorestate *rows;
} ProxyBackendCall;

/** Execution-only observations. Never place authorization or request data in cached plans. */
typedef struct ProxyBackendReport {
    const char *name;
    int64 rows;
    Jsonb *request;
} ProxyBackendReport;

/** Save caller privileges and a GUC nesting level before entering a protected owner execution block. */
typedef struct ProxyOwnerContext {
    Oid user;
    int security;
    int guc_level;
} ProxyOwnerContext;

/** Planner metadata contains only catalog facts and expression nodes, never claims or policy. */
enum ProxyPlanField { PROXY_PREDICATES, PROXY_ORDER, PROXY_LIMIT, PROXY_AGG_SPEC, PROXY_AGG_TABLE, PROXY_AGG_EMPTY };
bool pg_data_proxy_column_exact(Oid table, const Var *column);
const char *pg_data_proxy_column_type(const Var *column);
const char *pg_data_proxy_exact_column_type(Oid table, AttrNumber number);
Oid pg_data_proxy_rpc_relation(const char *name, ArrayType *groups, const char *column);
Jsonb *pg_data_proxy_rpc_predicates(Oid table, const char *filter);
void pg_data_proxy_upper_path(RelOptInfo *input, PlannerInfo *root, RelOptInfo *output);
ForeignScan *pg_data_proxy_upper_plan(const RelOptInfo *relation, List *target_list, Plan *outer_plan);
List *pg_data_proxy_constant_limit(const Query *query);
List *pg_data_proxy_plan(const PlannerInfo *root, RelOptInfo *relation, Oid table, List *clauses,
                         const Bitmapset *outer, List **values);
bool pg_data_proxy_parameter_clause(RelOptInfo *relation, Oid table, RestrictInfo *restriction);
const char *pg_data_proxy_bound_text(Oid type, Datum value);
Jsonb *pg_data_proxy_bind(ForeignScanState *node);
List *pg_data_proxy_capabilities(Oid table);
Jsonb *pg_data_proxy_backend_capabilities(const char *name);
bool pg_data_proxy_capable(const List *capabilities, const char *category, const char *type, const char *operation);

Oid pg_data_proxy_extension_owner(void);
ProxyOwnerContext pg_data_proxy_save_context(void);
void pg_data_proxy_enter_owner(const ProxyOwnerContext *context);
void pg_data_proxy_restore_context(const ProxyOwnerContext *context);
typedef struct ProxyBackendStream ProxyBackendStream;
ProxyBackendStream *pg_data_proxy_stream_begin(Oid table, TupleDesc descriptor, const Jsonb *work);
bool pg_data_proxy_stream_next(ProxyBackendStream *stream, TupleTableSlot *slot);
void pg_data_proxy_stream_end(ProxyBackendStream *stream);
void pg_data_proxy_stream_drain(void);
List *pg_data_proxy_stream_reports(const ProxyBackendStream *stream);
List *pg_data_proxy_table_scan(Oid table, TupleDesc descriptor, Tuplestorestate *rows, const Jsonb *work);
void pg_data_proxy_explain_backends(const ForeignScanState *node, struct ExplainState *explain);

const char *pg_data_proxy_table_option(Oid relation, const char *name);
const char *pg_data_proxy_unique_key(Oid relation);
bool pg_data_proxy_parse_estimate(const char *input, double *output);
Cost pg_data_proxy_startup_cost(Oid relation);

/** Canonical PostgreSQL temporal transmission format for backend-neutral bound values. */
const char *pg_data_proxy_temporal_output(Oid output, Datum datum);

void pg_data_proxy_begin_scan(ForeignScanState *node, int flags);
TupleTableSlot *pg_data_proxy_iterate_scan(ForeignScanState *node);
void pg_data_proxy_rescan(ForeignScanState *node);
void pg_data_proxy_end_scan(ForeignScanState *node);

#endif
