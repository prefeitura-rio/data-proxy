#ifndef PG_DATA_PROXY_WIRE_H
#define PG_DATA_PROXY_WIRE_H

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
    PROXY_TIMESTAMPTZ
} ProxyType;

enum { PROXY_UUID_BYTES = 16, PROXY_TEMPORAL_CAPACITY = 40 };

/** Version of the request that the plugin sends to a reader. A change to the shape of a request raises it, and the
 * readers in sync/src/sync/templates/postgres/views/routing/scan.sql reject any other value. */
#define PROXY_PROTOCOL_VERSION_TEXT "1"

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
    PROXY_INVALID_OPERATOR
} ProxyOperator;

typedef struct ProxyAtom {
    bool is_null;
    int64_t integer;
    bool boolean;
    unsigned char uuid[PROXY_UUID_BYTES];
    char temporal[PROXY_TEMPORAL_CAPACITY];
} ProxyAtom;

typedef struct ProxyPredicate {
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
size_t pg_data_proxy_aggregate_json(const ProxyPredicate *predicates, size_t count, const ProxyGroup *groups,
                                    size_t keys, const ProxyAggregate *aggregates, size_t items, char *output,
                                    size_t capacity);

bool pg_data_proxy_comparison_supported(ProxyType column, ProxyOperator operation, ProxyType value);
size_t pg_data_proxy_request_json(const ProxyPredicate *predicates, size_t count, const ProxyOrder *ordering,
                                  size_t keys, char *output, size_t capacity);

#endif
