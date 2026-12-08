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
  PROXY_BOOL
} ProxyType;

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
} ProxyAtom;

typedef struct ProxyPredicate {
  const char *column;
  ProxyType type;
  ProxyOperator operation;
  ProxyAtom value;
  bool array_is_null;
  const ProxyAtom *elements;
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

ProxyAggregateKind pg_data_proxy_aggregate(const char *name);
bool pg_data_proxy_aggregate_supported(ProxyAggregateKind function,
                                       ProxyType type, bool star);
size_t pg_data_proxy_aggregate_json(const ProxyPredicate *predicates,
                                    size_t count, const ProxyGroup *groups,
                                    size_t keys,
                                    const ProxyAggregate *aggregates,
                                    size_t items, char *output,
                                    size_t capacity);

bool pg_data_proxy_comparison_supported(ProxyType column,
                                        ProxyOperator operation,
                                        ProxyType value);
const char *pg_data_proxy_operator_name(ProxyOperator operation);
ProxyOperator pg_data_proxy_operator(const char *name);
size_t pg_data_proxy_request_json(const ProxyPredicate *predicates,
                                  size_t count, const ProxyOrder *ordering,
                                  size_t keys, char *output, size_t capacity);

#endif
