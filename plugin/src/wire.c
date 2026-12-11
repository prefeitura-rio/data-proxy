#include "postgres.h"
#include "wire.h"
#include "miscadmin.h"
#include "utils/numeric.h"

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

/** Raise the error for a request that the builder cannot encode. The planner builds every request from catalog data, so
 * this guards a defect and never a user error. */
static pg_noreturn void invalid_request(void)
{
    elog(ERROR, "invalid pg_data_proxy request state");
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

/** Push the value of an array predicate: an array of atoms, or null for a NULL array. */
static void predicate_array(JsonbParseState **state, const ProxyPredicate *value)
{
    key(state, "value");

    if (value->array_is_null) {
        member(state, (JsonbValue){.type = jbvNull});
        return;
    }

    pushJsonbValue(state, WJB_BEGIN_ARRAY, NULL);

    for (size_t i = 0; i < value->count; i++) {
        element(state, atom(value->type, &value->elements[i]));
    }

    pushJsonbValue(state, WJB_END_ARRAY, NULL);
}

static void predicate(JsonbParseState **state, const ProxyPredicate *value, size_t depth);

static const char *const combinators[] = {NULL, "and", "or", "not"};

/** Push AND, OR or NOT over child nodes. NOT takes exactly one child, and the others at least one. */
static void predicate_tree(JsonbParseState **state, const ProxyPredicate *value, size_t depth)
{
    if (value->combine > PROXY_NOT || value->child_count == 0 || value->children == NULL ||
        (value->combine == PROXY_NOT && value->child_count != 1)) {
        invalid_request();
    }

    pushJsonbValue(state, WJB_BEGIN_OBJECT, NULL);
    field(state, "op", string_value(combinators[value->combine]));
    key(state, "args");
    pushJsonbValue(state, WJB_BEGIN_ARRAY, NULL);

    for (size_t i = 0; i < value->child_count; i++) {
        predicate(state, &value->children[i], depth + 1);
    }

    pushJsonbValue(state, WJB_END_ARRAY, NULL);
    pushJsonbValue(state, WJB_END_OBJECT, NULL);
}

/** Push one typed comparison, including NULL and empty arrays. */
static void predicate_leaf(JsonbParseState **state, const ProxyPredicate *value)
{
    if (!predicate_valid(value)) {
        invalid_request();
    }

    pushJsonbValue(state, WJB_BEGIN_OBJECT, NULL);
    field(state, "column", string_value(value->column));
    field(state, "operator", string_value(operator_name(value->operation)));
    field(state, "type", string_value(type_name(value->type)));

    if (is_array_operation(value->operation)) {
        predicate_array(state, value);
    } else if (value->operation != PROXY_IS_NULL && value->operation != PROXY_IS_NOT_NULL) {
        field(state, "value", atom(value->type, &value->value));
    }

    pushJsonbValue(state, WJB_END_OBJECT, NULL);
}

/** Push one predicate node. A node deeper than the limit is a defect, and the recursion checks the stack. */
static void predicate(JsonbParseState **state, const ProxyPredicate *value, size_t depth)
{
    check_stack_depth();

    if (depth > PROXY_TREE_DEPTH) {
        invalid_request();
    }

    if (value->combine != PROXY_LEAF) {
        predicate_tree(state, value, depth);
    } else {
        predicate_leaf(state, value);
    }
}

/** Push complete ordering keys, never partially validated orderings. */
static void order(JsonbParseState **state, const ProxyOrder *value)
{
    if (value->column == NULL || *value->column == '\0' || !type_is_key(value->type)) {
        invalid_request();
    }

    pushJsonbValue(state, WJB_BEGIN_OBJECT, NULL);
    field(state, "column", string_value(value->column));
    field(state, "type", string_value(type_name(value->type)));
    field(state, "direction", string_value(value->descending ? "desc" : "asc"));
    field(state, "nulls", string_value(value->nulls_first ? "first" : "last"));
    pushJsonbValue(state, WJB_END_OBJECT, NULL);
}

/** Push the predicate array of a request. */
static void predicate_list(JsonbParseState **state, const ProxyPredicate *predicates, size_t count)
{
    key(state, "predicates");
    pushJsonbValue(state, WJB_BEGIN_ARRAY, NULL);

    for (size_t i = 0; i < count; i++) {
        predicate(state, &predicates[i], 1);
    }

    pushJsonbValue(state, WJB_END_ARRAY, NULL);
}

/** Push the ordering array of a request. */
static void order_list(JsonbParseState **state, const ProxyOrder *ordering, size_t keys)
{
    key(state, "order_by");
    pushJsonbValue(state, WJB_BEGIN_ARRAY, NULL);

    for (size_t i = 0; i < keys; i++) {
        order(state, &ordering[i]);
    }

    pushJsonbValue(state, WJB_END_ARRAY, NULL);
}

/** Open a request object and push what every request has: the operation, the version and the predicates. */
static void request_open(JsonbParseState **state, const char *operation, const ProxyPredicate *predicates, size_t count)
{
    if (count != 0 && predicates == NULL) {
        invalid_request();
    }

    pushJsonbValue(state, WJB_BEGIN_OBJECT, NULL);
    field(state, "operation", string_value(operation));
    field(state, "version", number_value(PROXY_PROTOCOL_VERSION));

    if (count != 0) {
        predicate_list(state, predicates, count);
    }
}

/** Close the request object and return it as jsonb. */
static Jsonb *request_close(JsonbParseState **state)
{
    return JsonbValueToJsonb(pushJsonbValue(state, WJB_END_OBJECT, NULL));
}

Jsonb *pg_data_proxy_request_jsonb(const ProxyPredicate *predicates, size_t count, const ProxyOrder *ordering,
                                   size_t keys, const int64_t *fetch)
{
    JsonbParseState *state = NULL;

    if ((keys != 0 && ordering == NULL) || (fetch != NULL && keys == 0) || (fetch != NULL && *fetch < 0)) {
        invalid_request();
    }

    request_open(&state, "scan", predicates, count);

    if (keys != 0) {
        order_list(&state, ordering, keys);
    }

    if (fetch != NULL) {
        field(&state, "limit", number_value(*fetch));
    }

    return request_close(&state);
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

/** Push one grouping key. */
static void group(JsonbParseState **state, const ProxyGroup *value)
{
    if (value->column == NULL || *value->column == '\0' || !type_is_key(value->type)) {
        invalid_request();
    }

    pushJsonbValue(state, WJB_BEGIN_OBJECT, NULL);
    field(state, "column", string_value(value->column));
    field(state, "type", string_value(type_name(value->type)));
    pushJsonbValue(state, WJB_END_OBJECT, NULL);
}

/** Push the grouping array of an aggregate request. It is present, and may be empty. */
static void group_list(JsonbParseState **state, const ProxyGroup *groups, size_t keys)
{
    key(state, "group_by");
    pushJsonbValue(state, WJB_BEGIN_ARRAY, NULL);

    for (size_t i = 0; i < keys; i++) {
        group(state, &groups[i]);
    }

    pushJsonbValue(state, WJB_END_ARRAY, NULL);
}

/** Push one aggregate function over a column or over all rows. */
static void aggregate_item(JsonbParseState **state, const ProxyAggregate *value)
{
    const bool star = value->column == NULL;

    if (!pg_data_proxy_aggregate_supported(value->function, value->type, star) || (!star && *value->column == '\0')) {
        invalid_request();
    }

    pushJsonbValue(state, WJB_BEGIN_OBJECT, NULL);
    field(state, "function", string_value(aggregate_functions[value->function]));

    if (!star) {
        field(state, "column", string_value(value->column));
        field(state, "type", string_value(type_name(value->type)));
    }

    pushJsonbValue(state, WJB_END_OBJECT, NULL);
}

/** Push the aggregate array of an aggregate request. */
static void aggregate_list(JsonbParseState **state, const ProxyAggregate *aggregates, size_t items)
{
    key(state, "aggregates");
    pushJsonbValue(state, WJB_BEGIN_ARRAY, NULL);

    for (size_t i = 0; i < items; i++) {
        aggregate_item(state, &aggregates[i]);
    }

    pushJsonbValue(state, WJB_END_ARRAY, NULL);
}

Jsonb *pg_data_proxy_aggregate_jsonb(const ProxyPredicate *predicates, size_t count, const ProxyGroup *groups,
                                     size_t keys, const ProxyAggregate *aggregates, size_t items)
{
    JsonbParseState *state = NULL;

    if (items == 0 || aggregates == NULL || (keys != 0 && groups == NULL)) {
        invalid_request();
    }

    request_open(&state, "aggregate", predicates, count);
    group_list(&state, groups, keys);
    aggregate_list(&state, aggregates, items);

    return request_close(&state);
}
