#ifndef PG_DATA_PROXY_OPTIONS_H
#define PG_DATA_PROXY_OPTIONS_H

#include <stdbool.h>

#define PG_DATA_PROXY_DEFAULT_ROWS 1000.0
#define PG_DATA_PROXY_STARTUP_COST 10.0
#define PG_DATA_PROXY_AGGREGATE_ROW_COST 0.005
#define PG_DATA_PROXY_SORT_COST_FACTOR 1.2
#define PG_DATA_PROXY_BOOLEAN_GROUP_VALUES 3
#define PG_DATA_PROXY_FETCH_ROWS 1024
#define PG_DATA_PROXY_ROW_CONTEXT_BYTES 8192

/* Parse a public row estimate without modifying output on failure. */
bool pg_data_proxy_parse_rows(const char *input, double *output);

#endif
