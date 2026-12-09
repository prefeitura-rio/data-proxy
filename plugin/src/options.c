#include "options.h"
#include <ctype.h>
#include <errno.h>
#include <math.h>
#include <stdlib.h>

/**
 * Parse a finite, nonnegative estimate; preserve output on failure.
 * @pre output is non-NULL.
 */
bool pg_data_proxy_parse_rows(const char *input, double *output)
{
    char *end;
    double value;

    if (input == NULL || *input == '\0' || isspace((unsigned char)*input)) {
        return false;
    }

    errno = 0;
    value = strtod(input, &end);
    if (end == input || *end != '\0' || errno == ERANGE || !isfinite(value) || value < 0) {
        return false;
    }

    *output = value;
    return true;
}
