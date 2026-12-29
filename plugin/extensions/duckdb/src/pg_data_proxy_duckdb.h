#ifndef PG_DATA_PROXY_DUCKDB_H
#define PG_DATA_PROXY_DUCKDB_H

#include "postgres.h"
#include "pg_data_proxy_backend.h"
#include "utils/jsonb.h"

const PgDataProxyCoreApi *duckdb_core(void);
const char *pg_data_proxy_ducklake_catalog(Jsonb *table);
const char *pg_data_proxy_bigquery_catalog(const char *name, const char *reference, const char *loader);
pg_noreturn void pg_data_proxy_unknown_connection(const char *name);

/** Private DuckDB renderers. No symbol in the core implements or calls these functions. */
const char *pg_data_proxy_temporal_output(Oid output, Datum datum);
const char *pg_data_proxy_duckdb_identifier(const char *name);
const char *pg_data_proxy_render_interval(Jsonb *interval, const char *name, const char *type);
const char *pg_data_proxy_render_policy(Jsonb *policy);
const char *pg_data_proxy_compose_request(Jsonb *request);

#endif
