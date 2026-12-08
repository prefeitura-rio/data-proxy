#include "wire.h"
#include <inttypes.h>
#include <stdio.h>
#include <string.h>

static const char *const operators[] = {
    "eq",  "neq",     "lt",          "lte",    "gt",
    "gte", "is_null", "is_not_null", "eq_any", "neq_all"};

/** Map supported operations to their fixed protocol names. */
const char *pg_data_proxy_operator_name(ProxyOperator operation) {
  return operation >= PROXY_EQ && operation < PROXY_INVALID_OPERATOR
             ? operators[operation]
             : NULL;
}

/** Reject unknown operation names without accepting SQL fragments. */
ProxyOperator pg_data_proxy_operator(const char *name) {
  if (name != NULL) {
    for (int i = PROXY_EQ; i < PROXY_INVALID_OPERATOR; i++) {
      if (strcmp(name, operators[i]) == 0)
        return (ProxyOperator)i;
    }
  }
  return PROXY_INVALID_OPERATOR;
}

/** Require exact Boolean pairs or supported signed integer widening. */
bool pg_data_proxy_comparison_supported(ProxyType column,
                                        ProxyOperator operation,
                                        ProxyType value) {
  if (pg_data_proxy_operator_name(operation) == NULL)
    return false;

  if (column == PROXY_BOOL)
    return value == PROXY_BOOL &&
           (operation == PROXY_EQ || operation == PROXY_NEQ ||
            operation >= PROXY_IS_NULL);

  return column == PROXY_INT8 && value >= PROXY_INT2 && value <= PROXY_INT8;
}

typedef struct JsonOutput {
  char *data;
  size_t length;
  size_t capacity;
} JsonOutput;

/** Append bytes after the public entry point verifies capacity. */
static bool append(JsonOutput *output, const char *text, size_t length) {
  if (length > SIZE_MAX - output->length - 1)
    return false;

  if (output->data != NULL) {
    if (output->length >= output->capacity ||
        length >= output->capacity - output->length)
      return false;

    memcpy(output->data + output->length, text, length);
  }

  output->length += length;
  return true;
}

/** Append fixed protocol punctuation and keywords. */
static bool literal(JsonOutput *output, const char *text) {
  return append(output, text, strlen(text));
}

/** Escape JSON control bytes while preserving UTF-8 catalog names. */
static bool string(JsonOutput *output, const char *text) {
  const unsigned char *cursor = (const unsigned char *)text;
  const char hex[] = "0123456789abcdef";

  if (text == NULL || !literal(output, "\""))
    return false;

  for (; *cursor != 0; cursor++) {
    if (*cursor == '"' || *cursor == '\\') {
      char escaped[] = {'\\', (char)*cursor};
      if (!append(output, escaped, sizeof(escaped)))
        return false;
    } else if (*cursor == '\n') {
      if (!literal(output, "\\n"))
        return false;
    } else if (*cursor < 0x20) {
      char escaped[] = {
          '\\', 'u', '0', '0', hex[*cursor >> 4], hex[*cursor & 15]};
      if (!append(output, escaped, sizeof(escaped)))
        return false;
    } else if (!append(output, (const char *)cursor, 1)) {
      return false;
    }
  }
  return literal(output, "\"");
}

/** Preserve integer precision by emitting decimal JSON strings. */
static bool atom(JsonOutput *output, ProxyType type, const ProxyAtom *value) {
  char number[32];
  int length;

  if (value->is_null)
    return literal(output, "null");

  if (type == PROXY_BOOL)
    return literal(output, value->boolean ? "true" : "false");

  length = snprintf(number, sizeof(number), "%" PRId64, value->integer);
  return length > 0 && (size_t)length < sizeof(number) &&
         string(output, number);
}

/** Validate and encode one typed predicate, including NULL and empty arrays. */
static bool predicate(JsonOutput *output, const ProxyPredicate *value) {
  const char *name = pg_data_proxy_operator_name(value->operation);
  bool array =
      value->operation == PROXY_EQ_ANY || value->operation == PROXY_NEQ_ALL;

  if (value->column == NULL || *value->column == '\0' ||
      !pg_data_proxy_comparison_supported(value->type, value->operation,
                                          value->type) ||
      (!array && (value->array_is_null || value->count != 0)) ||
      (array && ((value->array_is_null && value->count != 0) ||
                 (value->count != 0 && value->elements == NULL))))
    return false;

  if (!literal(output, "{\"column\":") || !string(output, value->column) ||
      !literal(output, ",\"operator\":") || !string(output, name) ||
      !literal(output, ",\"type\":") ||
      !string(output, value->type == PROXY_INT8 ? "bigint" : "boolean"))
    return false;

  if (value->operation == PROXY_IS_NULL ||
      value->operation == PROXY_IS_NOT_NULL)
    return literal(output, "}");

  if (!literal(output, ",\"value\":"))
    return false;

  if (!array)
    return atom(output, value->type, &value->value) && literal(output, "}");

  if (value->array_is_null)
    return literal(output, "null}");

  if (!literal(output, "["))
    return false;

  for (size_t i = 0; i < value->count; i++) {
    if ((i != 0 && !literal(output, ",")) ||
        !atom(output, value->type, &value->elements[i]))
      return false;
  }
  return literal(output, "]}");
}

/** Encode complete ordering keys, never partially validated orderings. */
static bool order(JsonOutput *output, const ProxyOrder *key) {
  if (key->column == NULL || *key->column == '\0' ||
      (key->type != PROXY_INT8 && key->type != PROXY_BOOL))
    return false;

  return literal(output, "{\"column\":") && string(output, key->column) &&
         literal(output, ",\"type\":") &&
         string(output, key->type == PROXY_INT8 ? "bigint" : "boolean") &&
         literal(output, ",\"direction\":") &&
         string(output, key->descending ? "desc" : "asc") &&
         literal(output, ",\"nulls\":") &&
         string(output, key->nulls_first ? "first" : "last") &&
         literal(output, "}");
}

/** Build one request during both the measuring pass and the writing pass. */
static bool request(JsonOutput *output, const char *operation,
                    const ProxyPredicate *predicates, size_t count,
                    const ProxyOrder *ordering, size_t keys) {
  if ((count != 0 && predicates == NULL) || (keys != 0 && ordering == NULL) ||
      !literal(output, "{\"operation\":") || !string(output, operation))
    return false;

  if (count != 0) {
    if (!literal(output, ",\"predicates\":["))
      return false;

    for (size_t i = 0; i < count; i++) {
      if ((i != 0 && !literal(output, ",")) ||
          !predicate(output, &predicates[i]))
        return false;
    }
    if (!literal(output, "]"))
      return false;
  }

  if (keys != 0) {
    if (!literal(output, ",\"order_by\":["))
      return false;

    for (size_t i = 0; i < keys; i++) {
      if ((i != 0 && !literal(output, ",")) || !order(output, &ordering[i]))
        return false;
    }
    if (!literal(output, "]"))
      return false;
  }
  return literal(output, "}");
}

/** Return required capacity including NUL, or zero without touching output on
 * failure. */
size_t pg_data_proxy_request_json(const ProxyPredicate *predicates,
                                  size_t count, const ProxyOrder *ordering,
                                  size_t keys, char *output, size_t capacity) {
  JsonOutput measured = {0};
  JsonOutput written = {.data = output, .capacity = capacity};

  if (!request(&measured, "scan", predicates, count, ordering, keys))
    return 0;

  if (output == NULL)
    return measured.length + 1;

  if (capacity <= measured.length)
    return 0;

  if (!request(&written, "scan", predicates, count, ordering, keys))
    return 0;

  output[written.length] = '\0';
  return written.length + 1;
}

static const char *const aggregate_functions[] = {"count", "sum", "avg", "min",
                                                  "max"};

/** Reject aggregate names outside the fixed protocol vocabulary. */
ProxyAggregateKind pg_data_proxy_aggregate(const char *name) {
  if (name != NULL) {
    for (int i = PROXY_COUNT; i < PROXY_INVALID_AGGREGATE; i++) {
      if (strcmp(name, aggregate_functions[i]) == 0)
        return (ProxyAggregateKind)i;
    }
  }
  return PROXY_INVALID_AGGREGATE;
}

/** Accept only aggregates with exact supported input and empty-input semantics.
 */
bool pg_data_proxy_aggregate_supported(ProxyAggregateKind function,
                                       ProxyType type, bool star) {
  if (function < PROXY_COUNT || function >= PROXY_INVALID_AGGREGATE)
    return false;

  if (star)
    return function == PROXY_COUNT && type == PROXY_UNSUPPORTED;

  return type == PROXY_INT8 || (function == PROXY_COUNT && type == PROXY_BOOL);
}

/** Encode a complete grouping and aggregate specification without caller SQL.
 */
static bool aggregate_request(JsonOutput *output,
                              const ProxyPredicate *predicates, size_t count,
                              const ProxyGroup *groups, size_t keys,
                              const ProxyAggregate *aggregates, size_t items) {
  if (items == 0 || aggregates == NULL || (keys != 0 && groups == NULL) ||
      !request(output, "aggregate", predicates, count, NULL, 0))
    return false;

  output->length--;
  if (!literal(output, ",\"group_by\":["))
    return false;

  for (size_t i = 0; i < keys; i++) {
    if (groups[i].column == NULL || *groups[i].column == '\0' ||
        (groups[i].type != PROXY_INT8 && groups[i].type != PROXY_BOOL) ||
        (i != 0 && !literal(output, ",")) || !literal(output, "{\"column\":") ||
        !string(output, groups[i].column) || !literal(output, ",\"type\":") ||
        !string(output, groups[i].type == PROXY_INT8 ? "bigint" : "boolean") ||
        !literal(output, "}"))
      return false;
  }

  if (!literal(output, "],\"aggregates\":["))
    return false;

  for (size_t i = 0; i < items; i++) {
    const ProxyAggregate *value = &aggregates[i];
    bool star = value->column == NULL;

    if (!pg_data_proxy_aggregate_supported(value->function, value->type,
                                           star) ||
        (!star && *value->column == '\0') ||
        (i != 0 && !literal(output, ",")) ||
        !literal(output, "{\"function\":") ||
        !string(output, aggregate_functions[value->function]))
      return false;

    if (!star &&
        (!literal(output, ",\"column\":") || !string(output, value->column) ||
         !literal(output, ",\"type\":") ||
         !string(output, value->type == PROXY_INT8 ? "bigint" : "boolean")))
      return false;

    if (!literal(output, "}"))
      return false;
  }
  return literal(output, "]}");
}

/** Measure first so malformed aggregates and short buffers never alter output.
 */
size_t pg_data_proxy_aggregate_json(const ProxyPredicate *predicates,
                                    size_t count, const ProxyGroup *groups,
                                    size_t keys,
                                    const ProxyAggregate *aggregates,
                                    size_t items, char *output,
                                    size_t capacity) {
  JsonOutput measured = {0};
  JsonOutput written = {.data = output, .capacity = capacity};

  if (!aggregate_request(&measured, predicates, count, groups, keys, aggregates,
                         items))
    return 0;

  if (output == NULL)
    return measured.length + 1;

  if (capacity <= measured.length ||
      !aggregate_request(&written, predicates, count, groups, keys, aggregates,
                         items))
    return 0;

  output[written.length] = '\0';
  return written.length + 1;
}
