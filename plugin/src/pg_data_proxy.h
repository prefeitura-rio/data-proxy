#ifndef PG_DATA_PROXY_H
#define PG_DATA_PROXY_H

#include "postgres.h"
#include "access/tupdesc.h"
#include "nodes/execnodes.h"
#include "utils/jsonb.h"
#include "utils/tuplestore.h"

enum { PG_DATA_PROXY_DEFAULT_ROWS = 1000, PG_DATA_PROXY_STARTUP_COST = 10, PG_DATA_PROXY_FETCH_ROWS = 1024 };

/** One authorized scan request and its PostgreSQL result contract. The caller owns the output tuplestore. */
typedef struct ProxyBackendCall {
    const char *name;
    Jsonb *request;
    TupleDesc descriptor;
    Tuplestorestate *rows;
} ProxyBackendCall;

/** Save caller privileges and a GUC nesting level before entering a protected owner execution block. */
typedef struct ProxyOwnerContext {
    Oid user;
    int security;
    int guc_level;
} ProxyOwnerContext;

Oid pg_data_proxy_extension_owner(void);
ProxyOwnerContext pg_data_proxy_save_context(void);
void pg_data_proxy_enter_owner(const ProxyOwnerContext *context);
void pg_data_proxy_restore_context(const ProxyOwnerContext *context);
void pg_data_proxy_backend_scan(const ProxyBackendCall *call);
void pg_data_proxy_table_scan(Oid table, TupleDesc descriptor, Tuplestorestate *rows);

const char *pg_data_proxy_table_option(Oid relation, const char *name);
const char *pg_data_proxy_unique_key(Oid relation);
bool pg_data_proxy_parse_rows(const char *input, double *output);

/** Render trusted policy data as DuckDB conditions. NULL policy permits no query. */
const char *pg_data_proxy_temporal_output(Oid output, Datum datum);
const char *pg_data_proxy_render_range(Jsonb *range, const char *name, const char *type);
const char *pg_data_proxy_render_policy(Jsonb *policy);
const char *pg_data_proxy_compose(Oid table);
const char *pg_data_proxy_compose_request(Jsonb *request);

void pg_data_proxy_begin_scan(ForeignScanState *node, int flags);
TupleTableSlot *pg_data_proxy_iterate_scan(ForeignScanState *node);
void pg_data_proxy_rescan(ForeignScanState *node);
void pg_data_proxy_end_scan(ForeignScanState *node);

#endif
