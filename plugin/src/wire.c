#include "postgres.h"
#include "wire.h"
#include "utils/numeric.h"

static const char *const operators[] = {"eq",      "neq",         "lt",     "lte",     "gt",      "gte",
                                        "is_null", "is_not_null", "eq_any", "neq_all", "distinct"};

/** Map a supported operation to its fixed protocol name. The planner builds every operation from a catalog lookup and
 * checks it with pg_data_proxy_comparison_supported, so the index is always in range. */
static const char *operator_name(ProxyOperator operation)
{
    return operators[operation];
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
    [PROXY_UUID] = {.name = "uuid", .ordering = true, .equality_only = true, .textual = true},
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

/** Require exact pairs of one type, or supported signed integer widening. Equality-only types allow no range operator.
 */
bool pg_data_proxy_comparison_supported(ProxyType column, ProxyOperator operation, ProxyType value)
{
    const TypeRule *rule = type_rule(column);

    if ((unsigned)operation >= (unsigned)PROXY_INVALID_OPERATOR || rule == NULL) {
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

/** The JSON string of a text. The builder keeps a pointer to the bytes until the request is complete, so it gets its
 * own copy in the memory context of the request. */
static JsonbValue string_value(const char *text)
{
    return (JsonbValue){.type = jbvString, .val.string.len = (int)strlen(text), .val.string.val = pstrdup(text)};
}

/** The JSON number of an integer. Only the version and the limit travel as numbers. */
static JsonbValue number_value(int64_t value)
{
    return (JsonbValue){.type = jbvNumeric, .val.numeric = int64_to_numeric(value)};
}

/** Push the key of an object member. */
static void key(JsonbParseState **state, const char *name)
{
    JsonbValue name_value = string_value(name);

    pushJsonbValue(state, WJB_KEY, &name_value);
}

/** Push the value of the member whose key was pushed last. */
static void member(JsonbParseState **state, JsonbValue value)
{
    pushJsonbValue(state, WJB_VALUE, &value);
}

/** Push one element of the array that is open. */
static void element(JsonbParseState **state, JsonbValue value)
{
    pushJsonbValue(state, WJB_ELEM, &value);
}

/** Push a member with its key and a scalar value. */
static void field(JsonbParseState **state, const char *name, JsonbValue value)
{
    key(state, name);
    member(state, value);
}

/** Preserve integer precision: integers travel as decimal strings, never as JSON numbers. */
static JsonbValue atom(ProxyType type, const ProxyAtom *value)
{
    if (value->is_null) {
        return (JsonbValue){.type = jbvNull};
    }

    if (type == PROXY_BOOL) {
        return (JsonbValue){.type = jbvBool, .val.boolean = value->boolean};
    }

    if (type_is_textual(type)) {
        return string_value(value->text);
    }

    return string_value(psprintf(INT64_FORMAT, value->integer));
}

/** Name the wire type of a supported column type. The planner stores only a type that has a rule, so the rule exists.
 */
static const char *type_name(ProxyType type)
{
    return type_rules[type].name;
}

static const char *const combinators[] = {NULL, "and", "or", "not"};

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

/** Open a request object with the operation and the version. */
void pg_data_proxy_open(JsonbParseState **state, const char *operation)
{
    pushJsonbValue(state, WJB_BEGIN_OBJECT, NULL);
    field(state, "operation", string_value(operation));
    field(state, "version", number_value(PROXY_PROTOCOL_VERSION));
}

/** Close the request object and return it as jsonb. */
Jsonb *pg_data_proxy_close(JsonbParseState **state)
{
    return JsonbValueToJsonb(pushJsonbValue(state, WJB_END_OBJECT, NULL));
}

/** Open a named array member: predicates, order_by, group_by or aggregates. */
void pg_data_proxy_begin_list(JsonbParseState **state, const char *name)
{
    key(state, name);
    pushJsonbValue(state, WJB_BEGIN_ARRAY, NULL);
}

void pg_data_proxy_end_list(JsonbParseState **state)
{
    pushJsonbValue(state, WJB_END_ARRAY, NULL);
}

/** Open AND, OR or NOT over the child nodes that follow. */
void pg_data_proxy_begin_tree(JsonbParseState **state, ProxyCombine combine)
{
    pushJsonbValue(state, WJB_BEGIN_OBJECT, NULL);
    field(state, "op", string_value(combinators[combine]));
    key(state, "args");
    pushJsonbValue(state, WJB_BEGIN_ARRAY, NULL);
}

void pg_data_proxy_end_tree(JsonbParseState **state)
{
    pushJsonbValue(state, WJB_END_ARRAY, NULL);
    pushJsonbValue(state, WJB_END_OBJECT, NULL);
}

/** Open one typed comparison. A value follows for every operator except the NULL tests. */
void pg_data_proxy_begin_comparison(JsonbParseState **state, ProxyColumn column, ProxyOperator operation)
{
    pushJsonbValue(state, WJB_BEGIN_OBJECT, NULL);
    field(state, "column", string_value(column.name));
    field(state, "operator", string_value(operator_name(operation)));
    field(state, "type", string_value(type_name(column.type)));
}

void pg_data_proxy_end_comparison(JsonbParseState **state)
{
    pushJsonbValue(state, WJB_END_OBJECT, NULL);
}

/** Push the value of a comparison. */
void pg_data_proxy_push_value(JsonbParseState **state, ProxyType type, const ProxyAtom *value)
{
    field(state, "value", atom(type, value));
}

/** Open the array value of eq_any or neq_all. The elements follow as array values, and a NULL array is null. */
void pg_data_proxy_begin_array_value(JsonbParseState **state)
{
    key(state, "value");
    pushJsonbValue(state, WJB_BEGIN_ARRAY, NULL);
}

void pg_data_proxy_null_array_value(JsonbParseState **state)
{
    field(state, "value", (JsonbValue){.type = jbvNull});
}

void pg_data_proxy_end_array_value(JsonbParseState **state)
{
    pushJsonbValue(state, WJB_END_ARRAY, NULL);
}

/** Push one ordering key. */
void pg_data_proxy_push_order(JsonbParseState **state, ProxyColumn column, bool descending, bool nulls_first)
{
    pushJsonbValue(state, WJB_BEGIN_OBJECT, NULL);
    field(state, "column", string_value(column.name));
    field(state, "type", string_value(type_name(column.type)));
    field(state, "direction", string_value(descending ? "desc" : "asc"));
    field(state, "nulls", string_value(nulls_first ? "first" : "last"));
    pushJsonbValue(state, WJB_END_OBJECT, NULL);
}

/** Push one grouping key. */
void pg_data_proxy_push_group(JsonbParseState **state, ProxyColumn column)
{
    pushJsonbValue(state, WJB_BEGIN_OBJECT, NULL);
    field(state, "column", string_value(column.name));
    field(state, "type", string_value(type_name(column.type)));
    pushJsonbValue(state, WJB_END_OBJECT, NULL);
}

/** Push one aggregate over a column, or over all rows when the column has no name. */
void pg_data_proxy_push_aggregate(JsonbParseState **state, ProxyAggregateKind function, ProxyColumn column)
{
    pushJsonbValue(state, WJB_BEGIN_OBJECT, NULL);
    field(state, "function", string_value(aggregate_functions[function]));

    if (column.name != NULL) {
        field(state, "column", string_value(column.name));
        field(state, "type", string_value(type_name(column.type)));
    }

    pushJsonbValue(state, WJB_END_OBJECT, NULL);
}

/** Push the number of rows to fetch. */
void pg_data_proxy_push_limit(JsonbParseState **state, int64_t fetch)
{
    field(state, "limit", number_value(fetch));
}

/** Push one array element. */
void pg_data_proxy_push_element(JsonbParseState **state, ProxyType type, const ProxyAtom *value)
{
    element(state, atom(type, value));
}
