#ifndef PG_DATA_PROXY_OPTIONS_H
#define PG_DATA_PROXY_OPTIONS_H

#include "postgres.h"
#include "nodes/pathnodes.h"
#include <stdbool.h>

#define PG_DATA_PROXY_DEFAULT_ROWS 1000.0
#define PG_DATA_PROXY_STARTUP_COST 10.0
#define PG_DATA_PROXY_AGGREGATE_ROW_COST 0.005
#define PG_DATA_PROXY_SORT_COST_FACTOR 1.2
#define PG_DATA_PROXY_BOOLEAN_GROUP_VALUES 3
#define PG_DATA_PROXY_FETCH_ROWS 1024
#define PG_DATA_PROXY_ROW_CONTEXT_BYTES 8192

/* Read one option of a foreign table, or NULL when it is absent. */
const char *pg_data_proxy_table_option(Oid relation, const char *name);
/* Return the declared unique key column, or NULL. Raise 22023 when the foreign table has no such column. */
const char *pg_data_proxy_unique_key(Oid relation);
/* Resolve the trusted reader of the read_function option, or raise an error. */
Oid pg_data_proxy_executor_function(const char *name);
/* Resolve the trusted reader of the aggregate_function option, or raise an error. */
Oid pg_data_proxy_aggregate_function(const char *name);

/* Report whether the pg_data_proxy.pushdown setting or the pushdown table option turns pushdown off. */
bool pg_data_proxy_pushdown_off(RelOptInfo *relation, Oid oid);
/* Define the pg_data_proxy.pushdown setting. */
void pg_data_proxy_define_settings(void);

/* Parse a public row estimate without modifying output on failure. */
bool pg_data_proxy_parse_rows(const char *input, double *output);

#endif
