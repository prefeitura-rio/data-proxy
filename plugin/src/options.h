#ifndef PG_DATA_PROXY_OPTIONS_H
#define PG_DATA_PROXY_OPTIONS_H

#include <stdbool.h>

#define PG_DATA_PROXY_DEFAULT_ROWS 1000.0

/* Parse a public row estimate without modifying output on failure. */
bool pg_data_proxy_parse_rows(const char *input, double *output);

#endif
