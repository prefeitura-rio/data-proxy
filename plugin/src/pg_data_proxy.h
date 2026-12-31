#ifndef PG_DATA_PROXY_H
#define PG_DATA_PROXY_H

#include "postgres.h"
#include "pg_data_proxy_backend.h"
#include "nodes/execnodes.h"
#include "nodes/pathnodes.h"

struct ExplainState;

extern const Cost pg_data_proxy_tuple_cost;
extern bool pg_data_proxy_explain_requests;

enum { PG_DATA_PROXY_FETCH_ROWS = 1024 };

/** Execution-only observations. Never place authorization or request data in cached plans. */
typedef struct ProxyBackendReport {
    const char *name;
    int64 rows;
    Jsonb *request;
} ProxyBackendReport;

/** Planner metadata contains only catalog facts and expression nodes, never claims or policy. */
enum ProxyPlanField { PROXY_PREDICATES, PROXY_ORDER, PROXY_LIMIT, PROXY_AGG_SPEC, PROXY_AGG_TABLE, PROXY_AGG_EMPTY };
/* options.c */
const char *pg_data_proxy_table_option(Oid relation, const char *name);
List *pg_data_proxy_backend_names(Oid table);
bool pg_data_proxy_parse_estimate(const char *input, double *output);
Cost pg_data_proxy_startup_cost(Oid relation);

/* plan.c */
const char *pg_data_proxy_column_type(const Var *column);
List *pg_data_proxy_constant_limit(const Query *query);
List *pg_data_proxy_plan(const PlannerInfo *root, RelOptInfo *relation, Oid table, List *clauses,
                         const Bitmapset *outer, const List *capabilities, List **values);
bool pg_data_proxy_parameter_clause(RelOptInfo *relation, Oid table, RestrictInfo *restriction,
                                    const List *capabilities);
const Var *pg_data_proxy_scan_column(Node *node, const RelOptInfo *relation, Oid table, const List *capabilities);
List *pg_data_proxy_order_key(const char *key, const char *type, bool descending, bool nulls_first);
Jsonb *pg_data_proxy_bind(ForeignScanState *node);
List *pg_data_proxy_capabilities(Oid table);
bool pg_data_proxy_capable(const List *capabilities, const char *category, const char *type, const char *operation);

/* upper.c */
void pg_data_proxy_upper_path(RelOptInfo *input, PlannerInfo *root, RelOptInfo *output);
ForeignScan *pg_data_proxy_upper_plan(const RelOptInfo *relation, List *target_list, Plan *outer_plan);

/* registry.c */
pg_noreturn void pg_data_proxy_spi_failed(const char *phase);
pg_noreturn void pg_data_proxy_backend_unavailable(const char *name);
void pg_data_proxy_as_owner(void (*action)(void *), void *argument);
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
