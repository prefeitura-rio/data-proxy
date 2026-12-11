#ifndef PG_DATA_PROXY_WIRE_H
#define PG_DATA_PROXY_WIRE_H

#include "utils/jsonb.h"
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

typedef enum ProxyType {
    PROXY_UNSUPPORTED,
    PROXY_INT2,
    PROXY_INT4,
    PROXY_INT8,
    PROXY_BOOL,
    PROXY_UUID,
    PROXY_DATE,
    PROXY_TIMESTAMP,
    PROXY_TIMESTAMPTZ,
    PROXY_TEXT,
    PROXY_NUMERIC
} ProxyType;

/** A text value, a numeric value, a uuid and a date or timestamp travel as text of at most this many bytes, with the
 * NUL. A predicate tree has at most PROXY_TREE_DEPTH levels. PROXY_PROTOCOL_VERSION is the version of the request that
 * the plugin sends to a reader. A change to the shape of a request raises it, and the readers in
 * sync/src/sync/templates/postgres/views/routing/scan.sql reject any other value. */
enum { PROXY_TEXT_CAPACITY = 256, PROXY_TREE_DEPTH = 32, PROXY_PROTOCOL_VERSION = 3 };

typedef enum ProxyOperator {
    PROXY_EQ,
    PROXY_NEQ,
    PROXY_LT,
    PROXY_LTE,
    PROXY_GT,
    PROXY_GTE,
    PROXY_IS_NULL,
    PROXY_IS_NOT_NULL,
    PROXY_EQ_ANY,
    PROXY_NEQ_ALL,
    PROXY_DISTINCT,
    PROXY_INVALID_OPERATOR
} ProxyOperator;

/** One value of a request. A text, numeric, uuid, date or timestamp value holds its canonical text. A bigint holds the
 * integer, which travels as a decimal string, and a boolean holds the flag. */
typedef struct ProxyAtom {
    bool is_null;
    int64_t integer;
    bool boolean;
    char text[PROXY_TEXT_CAPACITY];
} ProxyAtom;

/** A predicate tree node is a combinator over child nodes. */
typedef enum ProxyCombine { PROXY_LEAF, PROXY_AND, PROXY_OR, PROXY_NOT } ProxyCombine;

typedef enum ProxyAggregateKind {
    PROXY_COUNT,
    PROXY_SUM,
    PROXY_AVG,
    PROXY_MIN,
    PROXY_MAX,
    PROXY_INVALID_AGGREGATE
} ProxyAggregateKind;

/** The name of a column and its wire type, for a comparison, an ordering key or a grouping key. */
typedef struct ProxyColumn {
    const char *name;
    ProxyType type;
} ProxyColumn;

bool pg_data_proxy_aggregate_supported(ProxyAggregateKind function, ProxyType type, bool star);
bool pg_data_proxy_comparison_supported(ProxyType column, ProxyOperator operation, ProxyType value);

/** The builder of a request. The caller opens a request, pushes the members in this order, and closes it: the
 * predicates, then the ordering or the grouping and the aggregates, then the limit. A builder never sees a backend
 * value. The caller gives a ProxyAtom, which holds the text that PostgreSQL built. An invalid call raises an error,
 * because the planner builds every request from catalog data. */
void pg_data_proxy_open(JsonbParseState **state, const char *operation);
Jsonb *pg_data_proxy_close(JsonbParseState **state);
void pg_data_proxy_begin_list(JsonbParseState **state, const char *name);
void pg_data_proxy_end_list(JsonbParseState **state);
void pg_data_proxy_begin_tree(JsonbParseState **state, ProxyCombine combine);
void pg_data_proxy_end_tree(JsonbParseState **state);
void pg_data_proxy_begin_comparison(JsonbParseState **state, ProxyColumn column, ProxyOperator operation);
void pg_data_proxy_end_comparison(JsonbParseState **state);
void pg_data_proxy_push_value(JsonbParseState **state, ProxyType type, const ProxyAtom *value);
void pg_data_proxy_begin_array_value(JsonbParseState **state);
void pg_data_proxy_null_array_value(JsonbParseState **state);
void pg_data_proxy_push_element(JsonbParseState **state, ProxyType type, const ProxyAtom *value);
void pg_data_proxy_end_array_value(JsonbParseState **state);
void pg_data_proxy_push_order(JsonbParseState **state, ProxyColumn column, bool descending, bool nulls_first);
void pg_data_proxy_push_group(JsonbParseState **state, ProxyColumn column);
void pg_data_proxy_push_aggregate(JsonbParseState **state, ProxyAggregateKind function, ProxyColumn column);
void pg_data_proxy_push_limit(JsonbParseState **state, int64_t fetch);

#endif
