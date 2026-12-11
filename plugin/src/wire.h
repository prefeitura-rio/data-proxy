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

typedef struct ProxyAtom {
    bool is_null;
    int64_t integer;
    bool boolean;
    char text[PROXY_TEXT_CAPACITY];
} ProxyAtom;

/** A predicate node is a leaf (a comparison) or a combination of child nodes. A leaf is the zero value. */
typedef enum ProxyCombine { PROXY_LEAF, PROXY_AND, PROXY_OR, PROXY_NOT } ProxyCombine;

typedef struct ProxyPredicate {
    ProxyCombine combine;
    struct ProxyPredicate *children;
    size_t child_count;
    const char *column;
    ProxyType type;
    ProxyOperator operation;
    ProxyAtom value;
    bool array_is_null;
    ProxyAtom *elements;
    size_t count;
} ProxyPredicate;

typedef struct ProxyOrder {
    const char *column;
    ProxyType type;
    bool descending;
    bool nulls_first;
} ProxyOrder;

typedef enum ProxyAggregateKind {
    PROXY_COUNT,
    PROXY_SUM,
    PROXY_AVG,
    PROXY_MIN,
    PROXY_MAX,
    PROXY_INVALID_AGGREGATE
} ProxyAggregateKind;

typedef struct ProxyGroup {
    const char *column;
    ProxyType type;
} ProxyGroup;

typedef struct ProxyAggregate {
    ProxyAggregateKind function;
    const char *column;
    ProxyType type;
} ProxyAggregate;

bool pg_data_proxy_aggregate_supported(ProxyAggregateKind function, ProxyType type, bool star);
/** Build an aggregate request as jsonb. An invalid shape raises an error. */
Jsonb *pg_data_proxy_aggregate_jsonb(const ProxyPredicate *predicates, size_t count, const ProxyGroup *groups,
                                     size_t keys, const ProxyAggregate *aggregates, size_t items);

bool pg_data_proxy_comparison_supported(ProxyType column, ProxyOperator operation, ProxyType value);
/** Build a scan request as jsonb. A non-NULL fetch adds a limit of that many rows, and needs at least one ordering key.
 * An invalid shape raises an error. */
Jsonb *pg_data_proxy_request_jsonb(const ProxyPredicate *predicates, size_t count, const ProxyOrder *ordering,
                                   size_t keys, const int64_t *fetch);

#endif
