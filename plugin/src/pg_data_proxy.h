#ifndef PG_DATA_PROXY_H
#define PG_DATA_PROXY_H

#include "postgres.h"
#include "pg_data_proxy_backend.h"
#include "nodes/execnodes.h"
#include "nodes/pathnodes.h"

struct ExplainState;

extern const Cost pg_data_proxy_tuple_cost;

enum { PG_DATA_PROXY_DEFAULT_ROWS = 1000, PG_DATA_PROXY_STARTUP_COST = 4300, PG_DATA_PROXY_FETCH_ROWS = 1024 };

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
/* options.c */
const char *pg_data_proxy_table_option(Oid relation, const char *name);
List *pg_data_proxy_backend_names(Oid table);
const char *pg_data_proxy_unique_key(Oid relation);
bool pg_data_proxy_parse_estimate(const char *input, double *output);
Cost pg_data_proxy_startup_cost(Oid relation);

/* plan.c */
bool pg_data_proxy_column_exact(Oid table, const Var *column);
const char *pg_data_proxy_column_type(const Var *column);
List *pg_data_proxy_constant_limit(const Query *query);
List *pg_data_proxy_plan(const PlannerInfo *root, RelOptInfo *relation, Oid table, List *clauses,
                         const Bitmapset *outer, List **values);
bool pg_data_proxy_parameter_clause(RelOptInfo *relation, Oid table, RestrictInfo *restriction);
const Var *pg_data_proxy_scan_column(Node *node, const RelOptInfo *relation, Oid table);
Jsonb *pg_data_proxy_bind(ForeignScanState *node);
List *pg_data_proxy_capabilities(Oid table);
bool pg_data_proxy_capable(const List *capabilities, const char *category, const char *type, const char *operation);

/* upper.c */
void pg_data_proxy_upper_path(RelOptInfo *input, PlannerInfo *root, RelOptInfo *output);
ForeignScan *pg_data_proxy_upper_plan(const RelOptInfo *relation, List *target_list, Plan *outer_plan);

/* registry.c */
pg_noreturn void pg_data_proxy_spi_failed(const char *phase);
pg_noreturn void pg_data_proxy_backend_unavailable(const char *name);
Jsonb *pg_data_proxy_backend_capabilities(const char *name);
ProxyOwnerContext pg_data_proxy_save_context(void);
void pg_data_proxy_enter_owner(const ProxyOwnerContext *context);
void pg_data_proxy_restore_context(const ProxyOwnerContext *context);
Oid pg_data_proxy_owner(void);
typedef struct ProxyBackendHandler {
    Oid function;
    const char *name;
    const PgDataProxyBackendRoutine *routine;
} ProxyBackendHandler;
ProxyBackendHandler pg_data_proxy_backend_handler(Oid function);
ProxyBackendHandler pg_data_proxy_backend_resolve(const char *name, Jsonb *request);

/* stream.c */
typedef struct ProxyBackendStream ProxyBackendStream;
ProxyBackendStream *pg_data_proxy_stream_begin(Oid table, TupleDesc descriptor, const Jsonb *work);
bool pg_data_proxy_stream_next(ProxyBackendStream *stream, TupleTableSlot *slot);
void pg_data_proxy_stream_end(ProxyBackendStream *stream);
void pg_data_proxy_stream_drain(void);
List *pg_data_proxy_stream_reports(const ProxyBackendStream *stream);

/* scan.c */
void pg_data_proxy_begin_scan(ForeignScanState *node, int flags);
TupleTableSlot *pg_data_proxy_iterate_scan(ForeignScanState *node);
void pg_data_proxy_rescan(ForeignScanState *node);
void pg_data_proxy_end_scan(ForeignScanState *node);
void pg_data_proxy_explain_backends(const ForeignScanState *node, struct ExplainState *explain);

#endif
