#include "postgres.h"
#include "pg_data_proxy_duckdb.h"
#include "catalog/pg_type_d.h"
#include "fmgr.h"
#include "lib/stringinfo.h"
#include "utils/builtins.h"
#include "utils/lsyscache.h"

PG_FUNCTION_INFO_V1(pg_data_proxy_policy_filter);

typedef struct PolicyColumn {
    const char *name;
    const char *type;
} PolicyColumn;

/** Keep policy syntax separate from SQL. No policy member supplies an operator or SQL fragment. */
static pg_noreturn void invalid_policy(void)
{
    ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE), errmsg("invalid backend row policy")));
}

/** Require an object whose keys belong to this level of the policy grammar. */
static void policy_object(JsonbContainer *object, const char *const *keys, size_t count)
{
    JsonbIterator *iterator;
    JsonbIteratorToken token;
    JsonbValue value;

    if (!JsonContainerIsObject(object)) {
        invalid_policy();
    }

    iterator = JsonbIteratorInit(object);
    token = JsonbIteratorNext(&iterator, &value, true);
    while (token != WJB_DONE) {
        if (token == WJB_KEY) {
            bool known = false;

            for (size_t index = 0; index < count; index++) {
                if (strlen(keys[index]) == (size_t)value.val.string.len &&
                    memcmp(keys[index], value.val.string.val, (size_t)value.val.string.len) == 0) {
                    known = true;
                    break;
                }
            }
            if (!known) {
                invalid_policy();
            }
        }
        token = JsonbIteratorNext(&iterator, &value, true);
    }
}

/** Read a member. The caller decides whether a missing value is valid. */
static JsonbValue *policy_member(JsonbContainer *object, const char *name)
{
    return getKeyJsonValueFromContainer(object, name, (int)strlen(name), NULL);
}

/** Decode a required string, never a JSON number or a null. */
static const char *policy_string(const JsonbValue *value)
{
    if (value == NULL || value->type != jbvString) {
        invalid_policy();
    }
    return pnstrdup(value->val.string.val, (size_t)value->val.string.len);
}

/** Decode a container without treating a JSON scalar as an object or array. */
static JsonbContainer *policy_container(const JsonbValue *value)
{
    if (value == NULL || value->type != jbvBinary) {
        invalid_policy();
    }
    return value->val.binary.data;
}

/** Require a nonempty array. An empty grant or group must never widen access. */
static JsonbContainer *policy_array(const JsonbValue *value)
{
    JsonbContainer *array = policy_container(value);

    if (!JsonContainerIsArray(array) || JsonContainerSize(array) == 0) {
        invalid_policy();
    }
    return array;
}

/** Accept only decimal precision syntax, never arbitrary SQL in a source type. */
static bool policy_decimal(const char *type)
{
    const char *cursor;

    if (strncmp(type, "DECIMAL(", strlen("DECIMAL(")) == 0) {
        cursor = type + strlen("DECIMAL(");
    } else if (strncmp(type, "NUMERIC(", strlen("NUMERIC(")) == 0) {
        cursor = type + strlen("NUMERIC(");
    } else {
        return false;
    }
    if (*cursor < '0' || *cursor > '9') {
        return false;
    }
    cursor += strspn(cursor, "0123456789");
    if (*cursor != ',') {
        return false;
    }
    cursor++;
    if (*cursor < '0' || *cursor > '9') {
        return false;
    }
    cursor += strspn(cursor, "0123456789");
    return strcmp(cursor, ")") == 0;
}

/** Map the closed source-type alphabet to PostgreSQL input functions. */
static Oid policy_type(const char *type)
{
    static const struct {
        const char *name;
        Oid oid;
    } types[] = {{"VARCHAR", TEXTOID},
                 {"VARCHAR[]", TEXTOID},
                 {"BIGINT", INT8OID},
                 {"INTEGER", INT4OID},
                 {"INT", INT4OID},
                 {"SMALLINT", INT2OID},
                 {"BOOLEAN", BOOLOID},
                 {"UUID", UUIDOID},
                 {"DATE", DATEOID},
                 {"TIMESTAMP", TIMESTAMPOID},
                 {"TIMESTAMPTZ", TIMESTAMPTZOID},
                 {"TIMESTAMP WITH TIME ZONE", TIMESTAMPTZOID}};

    for (size_t index = 0; index < sizeof(types) / sizeof(types[0]); index++) {
        if (strcmp(type, types[index].name) == 0) {
            return types[index].oid;
        }
    }
    if (policy_decimal(type)) {
        return NUMERICOID;
    }
    invalid_policy();
}

/** Validate a scalar with PostgreSQL, then quote it for DuckDB. Never interpolate source type text as SQL. */
static const char *policy_literal(const JsonbValue *value, Oid type)
{
    const char *input_text = policy_string(value);
    Oid input;
    Oid parameter;
    Oid output;
    bool varlena;
    Datum parsed;

    getTypeInputInfo(type, &input, &parameter);
    getTypeOutputInfo(type, &output, &varlena);
    parsed = OidInputFunctionCall(input, pstrdup(input_text), parameter, -1);
    if (type == DATEOID || type == TIMESTAMPOID || type == TIMESTAMPTZOID) {
        return quote_literal_cstr(pg_data_proxy_temporal_output(output, parsed));
    }
    return quote_literal_cstr(OidOutputFunctionCall(output, parsed));
}

/** Render exact unit grants. A VARCHAR[] rule checks membership in the column list. */
static void policy_values(StringInfo sql, JsonbContainer *rule, const PolicyColumn *column)
{
    JsonbContainer *values = policy_array(policy_member(rule, "values"));
    const bool list = strcmp(column->type, "VARCHAR[]") == 0;
    const Oid oid = policy_type(column->type);

    if (list) {
        appendStringInfo(sql, "list_has_any(%s, [", pg_data_proxy_duckdb_identifier(column->name));
    } else {
        appendStringInfo(sql, "%s IN (", pg_data_proxy_duckdb_identifier(column->name));
    }
    for (uint32 index = 0; index < JsonContainerSize(values); index++) {
        appendStringInfo(sql, "%s%s", index == 0 ? "" : ", ",
                         policy_literal(getIthJsonbValueFromContainer(values, index), oid));
    }
    appendStringInfoString(sql, list ? "])" : ")");
}

/** Render intervals through the shared numeric and temporal renderer. Refuse unknown interval keys before rendering. */
static void policy_intervals(StringInfo sql, JsonbContainer *rule, const char *name, const char *type)
{
    static const char *const keys[] = {"type", "lower", "upper", "bounds"};
    JsonbContainer *intervals = policy_array(policy_member(rule, "intervals"));

    for (uint32 index = 0; index < JsonContainerSize(intervals); index++) {
        JsonbValue *interval = getIthJsonbValueFromContainer(intervals, index);

        policy_object(policy_container(interval), keys, sizeof(keys) / sizeof(keys[0]));
        appendStringInfo(sql, "%s%s", index == 0 ? "" : " OR ",
                         pg_data_proxy_render_interval(JsonbValueToJsonb(interval), name, type));
    }
}

/** Values and intervals on one rule are alternatives. Different rules in a group are conjuncts. */
static void policy_rule(StringInfo sql, JsonbContainer *rule)
{
    static const char *const keys[] = {"column", "type", "values", "intervals"};
    const char *name;
    const char *type;
    bool values;
    bool intervals;

    policy_object(rule, keys, sizeof(keys) / sizeof(keys[0]));
    name = policy_string(policy_member(rule, "column"));
    type = policy_string(policy_member(rule, "type"));
    values = policy_member(rule, "values") != NULL;
    intervals = policy_member(rule, "intervals") != NULL;
    if (*name == '\0' || (!values && !intervals)) {
        invalid_policy();
    }
    appendStringInfoChar(sql, '(');
    if (values) {
        policy_values(sql, rule, &(PolicyColumn){.name = name, .type = type});
    }
    if (intervals) {
        if (values) {
            appendStringInfoString(sql, " OR ");
        }
        policy_intervals(sql, rule, name, type);
    }
    appendStringInfoChar(sql, ')');
}

/** A group holds only all_of. Each member must grant something. */
static void policy_group(StringInfo sql, JsonbContainer *group)
{
    static const char *const keys[] = {"all_of"};
    JsonbContainer *rules;

    policy_object(group, keys, sizeof(keys) / sizeof(keys[0]));
    rules = policy_array(policy_member(group, "all_of"));
    appendStringInfoChar(sql, '(');
    for (uint32 index = 0; index < JsonContainerSize(rules); index++) {
        if (index != 0) {
            appendStringInfoString(sql, " AND ");
        }
        policy_rule(sql, policy_container(getIthJsonbValueFromContainer(rules, index)));
    }
    appendStringInfoChar(sql, ')');
}

/** A NULL policy permits no query. Otherwise enclose every group in the policy boundary before the composer adds quals.
 */
const char *pg_data_proxy_render_policy(Jsonb *policy)
{
    static const char *const keys[] = {"all", "any_of"};
    const JsonbValue *all;
    JsonbContainer *groups;
    StringInfoData sql;

    if (policy == NULL) {
        return NULL;
    }
    policy_object(&policy->root, keys, sizeof(keys) / sizeof(keys[0]));
    all = policy_member(&policy->root, "all");
    if (all != NULL) {
        if (JsonContainerSize(&policy->root) != 1 || all->type != jbvBool || !all->val.boolean) {
            invalid_policy();
        }
        return "(TRUE)";
    }
    groups = policy_array(policy_member(&policy->root, "any_of"));
    initStringInfo(&sql);
    appendStringInfoChar(&sql, '(');
    for (uint32 index = 0; index < JsonContainerSize(groups); index++) {
        if (index != 0) {
            appendStringInfoString(&sql, " OR ");
        }
        policy_group(&sql, policy_container(getIthJsonbValueFromContainer(groups, index)));
    }
    appendStringInfoChar(&sql, ')');
    return sql.data;
}

/** Owner-only SQL bridge for shared RPCs and explicit pg_regress bindings. Request roles cannot call it directly. */
Datum pg_data_proxy_policy_filter(PG_FUNCTION_ARGS)
{
    const char *sql = pg_data_proxy_render_policy(PG_ARGISNULL(0) ? NULL : PG_GETARG_JSONB_P(0));

    if (sql == NULL) {
        PG_RETURN_NULL();
    }
    PG_RETURN_TEXT_P(cstring_to_text(sql));
}
