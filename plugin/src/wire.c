#include "wire.h"
#include <inttypes.h>
#include <stdio.h>
#include <string.h>

static const char *const operators[] = {"eq",      "neq",         "lt",     "lte",     "gt",      "gte",
                                        "is_null", "is_not_null", "eq_any", "neq_all", "distinct"};

/** Map supported operations to their fixed protocol names. */
static const char *operator_name(ProxyOperator operation)
{
    return operation >= PROXY_EQ && operation < PROXY_INVALID_OPERATOR ? operators[operation] : NULL;
}

/** What the protocol allows for one column type. */
typedef struct TypeRule {
    const char *name;
    unsigned aggregates;
    bool ordering;
    bool equality_only;
    bool textual;
} TypeRule;

/** The aggregates that a type allows beyond count, as a mask of ProxyAggregateKind bits. */
#define AGGREGATE_BIT(kind) (1U << (kind))
#define MIN_MAX (AGGREGATE_BIT(PROXY_MIN) | AGGREGATE_BIT(PROXY_MAX))

static const TypeRule type_rules[] = {
    [PROXY_INT8] = {.name = "bigint",
                    .ordering = true,
                    .aggregates = AGGREGATE_BIT(PROXY_SUM) | AGGREGATE_BIT(PROXY_AVG) | MIN_MAX},
    [PROXY_BOOL] = {.name = "boolean", .ordering = true, .equality_only = true},
    [PROXY_UUID] = {.name = "uuid", .ordering = true, .equality_only = true},
    [PROXY_DATE] = {.name = "date", .ordering = true, .textual = true, .aggregates = MIN_MAX},
    [PROXY_TIMESTAMP] = {.name = "timestamp", .ordering = true, .textual = true, .aggregates = MIN_MAX},
    [PROXY_TIMESTAMPTZ] = {.name = "timestamptz", .ordering = true, .textual = true, .aggregates = MIN_MAX},
    [PROXY_TEXT] = {.name = "text", .ordering = true, .textual = true, .aggregates = MIN_MAX},
    [PROXY_NUMERIC] = {.name = "numeric",
                       .ordering = true,
                       .textual = true,
                       .aggregates = AGGREGATE_BIT(PROXY_SUM) | AGGREGATE_BIT(PROXY_AVG) | MIN_MAX},
};

/** Return the rule of a column type, or NULL for a type that the protocol does not carry. */
static const TypeRule *type_rule(ProxyType type)
{
    return type > PROXY_UNSUPPORTED && type < sizeof(type_rules) / sizeof(type_rules[0]) &&
                   type_rules[type].name != NULL
               ? &type_rules[type]
               : NULL;
}

/** Report whether a column of this type carries its value as text that PostgreSQL builds. */
static bool type_is_textual(ProxyType type)
{
    const TypeRule *rule = type_rule(type);

    return rule != NULL && rule->textual;
}

/** Report whether a column of this type may be a grouping or ordering key. */
static bool type_is_key(ProxyType type)
{
    const TypeRule *rule = type_rule(type);

    return rule != NULL && rule->ordering;
}

/** Require exact pairs of one type, or supported signed integer widening. Equality-only types allow no range operator.
 */
bool pg_data_proxy_comparison_supported(ProxyType column, ProxyOperator operation, ProxyType value)
{
    const TypeRule *rule = type_rule(column);

    if (operator_name(operation) == NULL || rule == NULL) {
        return false;
    }

    if (rule->equality_only) {
        return value == column && (operation == PROXY_EQ || operation == PROXY_NEQ || operation >= PROXY_IS_NULL);
    }

    if (rule->textual) {
        return value == column;
    }

    return value >= PROXY_INT2 && value <= PROXY_INT8;
}

typedef struct JsonOutput {
    char *data;
    size_t length;
    size_t capacity;
} JsonOutput;

/** Append bytes after the public entry point verifies capacity. */
static bool append(JsonOutput *output, const char *text, size_t length)
{
    if (length > SIZE_MAX - output->length - 1) {
        return false;
    }

    if (output->data != NULL) {
        if (output->length >= output->capacity || length >= output->capacity - output->length) {
            return false;
        }

        memcpy(output->data + output->length, text, length);
    }

    output->length += length;
    return true;
}

/** Append fixed protocol punctuation and keywords. */
static bool literal(JsonOutput *output, const char *text)
{
    return append(output, text, strlen(text));
}

enum { FIRST_PRINTABLE_BYTE = 0x20, HEX_DIGIT_BASE = 16, INT64_DECIMAL_CAPACITY = 32 };

/** Escape one byte of a JSON string. */
static bool escaped_byte(JsonOutput *output, unsigned char byte)
{
    static const char hex[] = "0123456789abcdef";

    if (byte == '"' || byte == '\\') {
        const char escaped[] = {'\\', (char)byte};

        return append(output, escaped, sizeof(escaped));
    }

    if (byte == '\n') {
        return literal(output, "\\n");
    }

    if (byte < FIRST_PRINTABLE_BYTE) {
        const char escaped[] = {'\\', 'u', '0', '0', hex[byte / HEX_DIGIT_BASE], hex[byte % HEX_DIGIT_BASE]};

        return append(output, escaped, sizeof(escaped));
    }

    return append(output, (const char *)&byte, 1);
}

/** Escape JSON control bytes while preserving UTF-8 catalog names. */
static bool string(JsonOutput *output, const char *text)
{
    if (text == NULL || !literal(output, "\"")) {
        return false;
    }

    for (const unsigned char *cursor = (const unsigned char *)text; *cursor != 0; cursor++) {
        if (!escaped_byte(output, *cursor)) {
            return false;
        }
    }

    return literal(output, "\"");
}

/** The UUID text has 32 hex digits and 4 hyphens. A hyphen precedes the bytes at these positions. */
enum { UUID_TEXT_CAPACITY = (2 * PROXY_UUID_BYTES) + 4 + 1, NIBBLE_BITS = 4, NIBBLE_MASK = 0x0F };

static const bool uuid_hyphen_before[PROXY_UUID_BYTES] = {[4] = true, [6] = true, [8] = true, [10] = true};

/** Emit a UUID as its canonical lowercase text, in the 8-4-4-4-12 form. */
static bool uuid_text(JsonOutput *output, const unsigned char *bytes)
{
    static const char hex[] = "0123456789abcdef";
    char text[UUID_TEXT_CAPACITY];
    size_t position = 0;

    for (size_t i = 0; i < PROXY_UUID_BYTES; i++) {
        if (uuid_hyphen_before[i]) {
            text[position++] = '-';
        }
        text[position++] = hex[bytes[i] >> NIBBLE_BITS];
        text[position++] = hex[bytes[i] & NIBBLE_MASK];
    }

    text[position] = '\0';

    return string(output, text);
}

/** Preserve integer precision by emitting decimal JSON strings. */
static bool atom(JsonOutput *output, ProxyType type, const ProxyAtom *value)
{
    char number[INT64_DECIMAL_CAPACITY];
    int length;

    if (value->is_null) {
        return literal(output, "null");
    }

    if (type == PROXY_BOOL) {
        return literal(output, value->boolean ? "true" : "false");
    }

    if (type == PROXY_UUID) {
        return uuid_text(output, value->uuid);
    }

    if (type_is_textual(type)) {
        return string(output, value->text);
    }

    length = snprintf(number, sizeof(number), "%" PRId64, value->integer);
    return length > 0 && (size_t)length < sizeof(number) && string(output, number);
}

/** Name the wire type of a supported column type. */
static const char *type_name(ProxyType type)
{
    const TypeRule *rule = type_rule(type);

    return rule != NULL ? rule->name : NULL;
}

/** Report whether the operation compares against an array. */
static bool is_array_operation(ProxyOperator operation)
{
    return operation == PROXY_EQ_ANY || operation == PROXY_NEQ_ALL;
}

/** Check the predicate shape: NULL and empty arrays are valid, other mixes are not. */
static bool predicate_valid(const ProxyPredicate *value)
{
    if (value->child_count != 0 || value->column == NULL || *value->column == '\0' ||
        !pg_data_proxy_comparison_supported(value->type, value->operation, value->type)) {
        return false;
    }

    if (!is_array_operation(value->operation)) {
        return !value->array_is_null && value->count == 0;
    }

    if (value->array_is_null) {
        return value->count == 0;
    }

    return value->count == 0 || value->elements != NULL;
}

/** Encode the array value of a predicate, or null for a NULL array. */
static bool predicate_array(JsonOutput *output, const ProxyPredicate *value)
{
    if (value->array_is_null) {
        return literal(output, "null}");
    }

    if (!literal(output, "[")) {
        return false;
    }

    for (size_t i = 0; i < value->count; i++) {
        if ((i != 0 && !literal(output, ",")) || !atom(output, value->type, &value->elements[i])) {
            return false;
        }
    }

    return literal(output, "]}");
}

static bool predicate(JsonOutput *output, const ProxyPredicate *value, size_t depth);

static const char *const combinators[] = {NULL, "and", "or", "not"};

/** Encode AND, OR or NOT over child nodes. NOT takes exactly one child, and the others at least one. */
static bool predicate_tree(JsonOutput *output, const ProxyPredicate *value, size_t depth)
{
    if (value->combine > PROXY_NOT || value->child_count == 0 || value->children == NULL ||
        (value->combine == PROXY_NOT && value->child_count != 1) || !literal(output, "{\"op\":") ||
        !string(output, combinators[value->combine]) || !literal(output, ",\"args\":[")) {
        return false;
    }

    for (size_t i = 0; i < value->child_count; i++) {
        if ((i != 0 && !literal(output, ",")) || !predicate(output, &value->children[i], depth + 1)) {
            return false;
        }
    }

    return literal(output, "]}");
}

/** Validate and encode one typed predicate node, including NULL and empty arrays. A node deeper than the limit fails.
 */
static bool predicate(JsonOutput *output, const ProxyPredicate *value, size_t depth)
{
    if (depth > PROXY_TREE_DEPTH) {
        return false;
    }

    if (value->combine != PROXY_LEAF) {
        return predicate_tree(output, value, depth);
    }

    if (!predicate_valid(value)) {
        return false;
    }

    if (!literal(output, "{\"column\":") || !string(output, value->column) || !literal(output, ",\"operator\":") ||
        !string(output, operator_name(value->operation)) || !literal(output, ",\"type\":") ||
        !string(output, type_name(value->type))) {
        return false;
    }

    if (value->operation == PROXY_IS_NULL || value->operation == PROXY_IS_NOT_NULL) {
        return literal(output, "}");
    }

    if (!literal(output, ",\"value\":")) {
        return false;
    }

    if (!is_array_operation(value->operation)) {
        return atom(output, value->type, &value->value) && literal(output, "}");
    }

    return predicate_array(output, value);
}

/** Encode complete ordering keys, never partially validated orderings. */
static bool order(JsonOutput *output, const ProxyOrder *key)
{
    if (key->column == NULL || *key->column == '\0' || !type_is_key(key->type)) {
        return false;
    }

    return literal(output, "{\"column\":") && string(output, key->column) && literal(output, ",\"type\":") &&
           string(output, type_name(key->type)) && literal(output, ",\"direction\":") &&
           string(output, key->descending ? "desc" : "asc") && literal(output, ",\"nulls\":") &&
           string(output, key->nulls_first ? "first" : "last") && literal(output, "}");
}

/** Encode the predicate array of a request. */
static bool predicate_list(JsonOutput *output, const ProxyPredicate *predicates, size_t count)
{
    if (!literal(output, ",\"predicates\":[")) {
        return false;
    }

    for (size_t i = 0; i < count; i++) {
        if ((i != 0 && !literal(output, ",")) || !predicate(output, &predicates[i], 1)) {
            return false;
        }
    }

    return literal(output, "]");
}

/** Encode the ordering array of a request. */
static bool order_list(JsonOutput *output, const ProxyOrder *ordering, size_t keys)
{
    if (!literal(output, ",\"order_by\":[")) {
        return false;
    }

    for (size_t i = 0; i < keys; i++) {
        if ((i != 0 && !literal(output, ",")) || !order(output, &ordering[i])) {
            return false;
        }
    }

    return literal(output, "]");
}

/** Build one request during both the measuring pass and the writing pass. */
/** Encode the fetch limit of a request. */
static bool limit_field(JsonOutput *output, int64_t fetch)
{
    char number[INT64_DECIMAL_CAPACITY];
    int length = snprintf(number, sizeof(number), "%" PRId64, fetch);

    return fetch >= 0 && length > 0 && (size_t)length < sizeof(number) && literal(output, ",\"limit\":") &&
           literal(output, number);
}

static bool request(JsonOutput *output, const char *operation, const ProxyPredicate *predicates, size_t count,
                    const ProxyOrder *ordering, size_t keys, const int64_t *fetch)
{
    if ((count != 0 && predicates == NULL) || (keys != 0 && ordering == NULL) || (fetch != NULL && keys == 0) ||
        !literal(output, "{\"operation\":") || !string(output, operation) ||
        !literal(output, ",\"version\":" PROXY_PROTOCOL_VERSION_TEXT)) {
        return false;
    }

    if (count != 0 && !predicate_list(output, predicates, count)) {
        return false;
    }

    if (keys != 0 && !order_list(output, ordering, keys)) {
        return false;
    }

    if (fetch != NULL && !limit_field(output, *fetch)) {
        return false;
    }

    return literal(output, "}");
}

/** Return required capacity including NUL, or zero without touching output on
 * failure. */
size_t pg_data_proxy_request_json(const ProxyPredicate *predicates, size_t count, const ProxyOrder *ordering,
                                  size_t keys, const int64_t *fetch, char *output, size_t capacity)
{
    JsonOutput measured = {0};
    JsonOutput written = {.data = output, .capacity = capacity};

    if (!request(&measured, "scan", predicates, count, ordering, keys, fetch)) {
        return 0;
    }

    if (output == NULL) {
        return measured.length + 1;
    }

    if (capacity <= measured.length) {
        return 0;
    }

    if (!request(&written, "scan", predicates, count, ordering, keys, fetch)) {
        return 0;
    }

    output[written.length] = '\0';
    return written.length + 1;
}

static const char *const aggregate_functions[] = {"count", "sum", "avg", "min", "max"};

/** Accept only aggregates with exact supported input and empty-input semantics.
 */
bool pg_data_proxy_aggregate_supported(ProxyAggregateKind function, ProxyType type, bool star)
{
    const TypeRule *rule = type_rule(type);

    if (function < PROXY_COUNT || function >= PROXY_INVALID_AGGREGATE) {
        return false;
    }

    if (star) {
        return function == PROXY_COUNT && type == PROXY_UNSUPPORTED;
    }

    return rule != NULL && (function == PROXY_COUNT || (rule->aggregates & AGGREGATE_BIT(function)) != 0);
}

/** Encode one grouping key. */
static bool group(JsonOutput *output, const ProxyGroup *key)
{
    if (key->column == NULL || *key->column == '\0' || !type_is_key(key->type)) {
        return false;
    }

    return literal(output, "{\"column\":") && string(output, key->column) && literal(output, ",\"type\":") &&
           string(output, type_name(key->type)) && literal(output, "}");
}

/** Encode the grouping array of an aggregate request. */
static bool group_list(JsonOutput *output, const ProxyGroup *groups, size_t keys)
{
    if (!literal(output, ",\"group_by\":[")) {
        return false;
    }

    for (size_t i = 0; i < keys; i++) {
        if ((i != 0 && !literal(output, ",")) || !group(output, &groups[i])) {
            return false;
        }
    }

    return literal(output, "]");
}

/** Encode one aggregate function over a column or over all rows. */
static bool aggregate_item(JsonOutput *output, const ProxyAggregate *value)
{
    bool star = value->column == NULL;

    if (!pg_data_proxy_aggregate_supported(value->function, value->type, star) || (!star && *value->column == '\0') ||
        !literal(output, "{\"function\":") || !string(output, aggregate_functions[value->function])) {
        return false;
    }

    if (!star && (!literal(output, ",\"column\":") || !string(output, value->column) ||
                  !literal(output, ",\"type\":") || !string(output, type_name(value->type)))) {
        return false;
    }

    return literal(output, "}");
}

/** Encode the aggregate array of an aggregate request. */
static bool aggregate_list(JsonOutput *output, const ProxyAggregate *aggregates, size_t items)
{
    if (!literal(output, ",\"aggregates\":[")) {
        return false;
    }

    for (size_t i = 0; i < items; i++) {
        if ((i != 0 && !literal(output, ",")) || !aggregate_item(output, &aggregates[i])) {
            return false;
        }
    }

    return literal(output, "]");
}

/** Encode a complete grouping and aggregate specification without caller SQL.
 */
static bool aggregate_request(JsonOutput *output, const ProxyPredicate *predicates, size_t count,
                              const ProxyGroup *groups, size_t keys, const ProxyAggregate *aggregates, size_t items)
{
    if (items == 0 || aggregates == NULL || (keys != 0 && groups == NULL) ||
        !request(output, "aggregate", predicates, count, NULL, 0, NULL)) {
        return false;
    }

    output->length--;

    return group_list(output, groups, keys) && aggregate_list(output, aggregates, items) && literal(output, "}");
}

/** Measure first so malformed aggregates and short buffers never alter output.
 */
size_t pg_data_proxy_aggregate_json(const ProxyPredicate *predicates, size_t count, const ProxyGroup *groups,
                                    size_t keys, const ProxyAggregate *aggregates, size_t items, char *output,
                                    size_t capacity)
{
    JsonOutput measured = {0};
    JsonOutput written = {.data = output, .capacity = capacity};

    if (!aggregate_request(&measured, predicates, count, groups, keys, aggregates, items)) {
        return 0;
    }

    if (output == NULL) {
        return measured.length + 1;
    }

    if (capacity <= measured.length ||
        !aggregate_request(&written, predicates, count, groups, keys, aggregates, items)) {
        return 0;
    }

    output[written.length] = '\0';
    return written.length + 1;
}
