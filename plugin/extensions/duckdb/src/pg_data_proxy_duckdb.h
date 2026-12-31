#ifndef PG_DATA_PROXY_DUCKDB_H
#define PG_DATA_PROXY_DUCKDB_H

#include "postgres.h"
#include "pg_data_proxy_backend.h"
#include "utils/jsonb.h"
#include "lib/stringinfo.h"
#include "tcop/dest.h"

/* compose.c */
const char *duckdb_identifier(const char *name);
const char *duckdb_compose_request(Jsonb *request);

/* interval.c */
bool duckdb_decimal_type(const char *type, int *precision, int *scale);
const char *duckdb_render_interval(Jsonb *interval, const char *name, const char *type);

/* policy.c */
const char *duckdb_render_policy(Jsonb *policy);

/* source.c */
const char *duckdb_ducklake_catalog(const char *schema, const char *path);
const char *duckdb_bigquery_catalog(const char *name, const char *reference, const char *loader);
pg_noreturn void duckdb_unknown_connection(const char *name);
void duckdb_setup(void);
void duckdb_attach(Jsonb *request, const char **phase);
pg_noreturn void duckdb_spi_failed(const char *phase);
pg_noreturn void duckdb_unavailable(const char *name);

/* transport.c */
pg_noreturn void duckdb_wrong_shape(const char *message);
typedef struct DuckdbTransport DuckdbTransport;
DuckdbTransport *duckdb_transport_create(const PgDataProxyBackendScan *scan);
void duckdb_transport_query(StringInfo sql, const PgDataProxyBackendScan *call, const char *composed,
                            DuckdbTransport *transport);
bool duckdb_transport_shape(const PgDataProxyBackendScan *call, DuckdbTransport *transport, TupleDesc actual);
DestReceiver *duckdb_transport_receiver(DuckdbTransport *transport, Tuplestorestate *rows);
void duckdb_transport_close(DuckdbTransport *transport);

#endif
