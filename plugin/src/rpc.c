#include "postgres.h"
#include "pg_data_proxy.h"
#include "access/relation.h"
#include "catalog/namespace.h"
#include "catalog/pg_type_d.h"
#include "executor/executor.h"
#include "executor/spi.h"
#include "fmgr.h"
#include "funcapi.h"
#include "lib/stringinfo.h"
#include "miscadmin.h"
#include "nodes/makefuncs.h"
#include "utils/acl.h"
#include "utils/array.h"
#include "utils/builtins.h"
#include "utils/fmgroids.h"
#include "utils/guc.h"
#include "utils/json.h"
#include "utils/lsyscache.h"
#include "utils/rel.h"
#include "utils/pg_locale.h"

/** RPC syntax errors never become SQL fragments or partial requests. */
static pg_noreturn void invalid_filter(const char *message)
{
    ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE), errmsg("%s", message)));
}

/** Keep privileged error reporting out of the token-check expression. */
static pg_noreturn void rpc_denied(void)
{
    ereport(ERROR,
            (errcode(MAKE_SQLSTATE('P', 'T', '4', '0', '3')), errmsg("token does not reach the requested schema")));
}

/** SPI failures retain their own class instead of looking like absent authorization. */
static pg_noreturn void rpc_spi_failed(void)
{
    elog(ERROR, "RPC authorization lookup failed");
}

/** A routed schema is context, never authority. Check token reach before resolving any relation. */
static const char *rpc_schema(void)
{
    const char *headers = GetConfigOption("request.headers", true, false);
    Jsonb *document;
    JsonbValue value;
    const char *schema;
    Oid type = TEXTOID;
    Datum argument;
    bool isnull;
    bool permitted;

    if (headers == NULL || headers[0] == '\0') {
        invalid_filter("X-Data-Proxy-Schema is required");
    }
    document = DatumGetJsonbP(DirectFunctionCall1(jsonb_in, CStringGetDatum(headers)));
    if (!JB_ROOT_IS_OBJECT(document) ||
        getKeyJsonValueFromContainer(&document->root, "x-data-proxy-schema", (int)strlen("x-data-proxy-schema"),
                                     &value) == NULL ||
        value.type != jbvString) {
        invalid_filter("X-Data-Proxy-Schema must name a schema");
    }
    schema = pnstrdup(value.val.string.val, (size_t)value.val.string.len);
    argument = CStringGetTextDatum(schema);
    if (SPI_connect() != SPI_OK_CONNECT ||
        SPI_execute_with_args("SELECT rbac.reaches($1) AND rbac.can('read_api')", 1, &type, &argument, NULL, true, 1) !=
            SPI_OK_SELECT ||
        SPI_processed != 1) {
        rpc_spi_failed();
    }
    permitted = DatumGetBool(SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull));
    SPI_finish();
    if (isnull || !permitted) {
        rpc_denied();
    }
    return schema;
}

/** Split only outside quoted values and parentheses. Dots and commas inside a value remain data. */
static List *filter_parts(char *input, char separator)
{
    List *parts = NIL;
    char *start = input;
    bool quoted = false;
    int depth = 0;

    for (char *cursor = input; *cursor != '\0'; cursor++) {
        if (quoted && *cursor == '\\' && cursor[1] != '\0') {
            cursor++;
        } else if (*cursor == '"') {
            quoted = !quoted;
        } else if (!quoted && *cursor == '(') {
            depth++;
        } else if (!quoted && *cursor == ')') {
            depth--;
        } else if (!quoted && depth == 0 && *cursor == separator) {
            *cursor = '\0';
            parts = lappend(parts, start);
            start = cursor + 1;
        }
        if (depth < 0) {
            invalid_filter("unbalanced filter parentheses");
        }
    }
    if (quoted || depth != 0 || start[0] == '\0') {
        invalid_filter("incomplete filter");
    }
    return lappend(parts, start);
}

/** Quoting protects delimiters, not SQL. SQL quoting occurs only in the backend renderer. */
static const char *filter_unquote(const char *value)
{
    StringInfoData text;
    const size_t length = strlen(value);

    if (value[0] != '"') {
        return value;
    }
    if (length < 2 || value[length - 1] != '"') {
        invalid_filter("unterminated quoted filter value");
    }
    initStringInfo(&text);
    for (size_t index = 1; index + 1 < length; index++) {
        if (value[index] == '\\' || value[index] == '"') {
            index++;
            if (index + 1 >= length || (value[index - 1] == '"' && value[index] != '"')) {
                invalid_filter("invalid quoted filter escape");
            }
        }
        appendStringInfoChar(&text, value[index]);
    }
    return text.data;
}

/** The exact type alphabet excludes user-defined input functions and representation-changing source casts. */
static const FormData_pg_attribute *rpc_column(Relation relation, const char *name)
{
    const AttrNumber number = get_attnum(RelationGetRelid(relation), name);
    const FormData_pg_attribute *attribute;

    if (number <= 0) {
        invalid_filter("unknown RPC column");
    }
    attribute = TupleDescAttr(RelationGetDescr(relation), number - 1);
    if (pg_data_proxy_exact_column_type(RelationGetRelid(relation), number) == NULL ||
        (attribute->atttypid == TEXTOID && (!pg_newlocale_from_collation(attribute->attcollation)->deterministic ||
                                            !pg_newlocale_from_collation(attribute->attcollation)->collate_is_c))) {
        ereport(ERROR, (errcode(MAKE_SQLSTATE('P', 'T', '4', '0', '9')),
                        errmsg("RPC column has no exact backend representation")));
    }
    return attribute;
}

/** Parse values through PostgreSQL's own built-in input functions without rounding to the column typmod. */
static void filter_scalar(StringInfo json, const FormData_pg_attribute *column, const char *value)
{
    Oid input;
    Oid parameter;
    Datum datum;

    getTypeInputInfo(column->atttypid, &input, &parameter);
    datum = OidInputFunctionCall(input, pstrdup(filter_unquote(value)), parameter, -1);
    escape_json(json, pg_data_proxy_bound_text(column->atttypid, datum));
}

/** Translate the public operator names to the closed backend alphabet. */
static const char *filter_operator(const char *operation)
{
    static const char *const operators[] = {"eq", "neq", "lt", "lte", "gt", "gte", "like", "ilike"};

    for (size_t index = 0; index < lengthof(operators); index++) {
        if (strcmp(operation, operators[index]) == 0) {
            return operators[index];
        }
    }
    invalid_filter("unsupported filter operator");
}

/** IS has no bound value and must retain SQL NULL semantics. */
static const char *filter_is(const char *value, Oid type)
{
    if (strcmp(value, "null") == 0) {
        return "is_null";
    }
    if (type == BOOLOID && strcmp(value, "true") == 0) {
        return "is_true";
    }
    if (type == BOOLOID && strcmp(value, "false") == 0) {
        return "is_false";
    }
    invalid_filter("unsupported IS filter value");
}

/** An IN list has its own delimiter scope, including quoted commas and empty lists. */
static void filter_array(StringInfo json, const FormData_pg_attribute *column, char *value)
{
    const size_t length = strlen(value);

    if (length < 2 || value[0] != '(' || value[length - 1] != ')') {
        invalid_filter("IN requires a parenthesized value list");
    }
    value[length - 1] = '\0';
    appendStringInfoChar(json, '[');
    if (value[1] != '\0') {
        bool first = true;

        foreach_ptr(const char, item, filter_parts(value + 1, ','))
        {
            if (!first) {
                appendStringInfoChar(json, ',');
            }
            filter_scalar(json, column, item);
            first = false;
        }
    }
    appendStringInfoChar(json, ']');
}

/** PostgREST accepts * as the SQL LIKE wildcard alias. Keep case folding tied to the checked collation. */
static void filter_pattern(const char *operation, const FormData_pg_attribute *column, char *value)
{
    if (strcmp(operation, "like") == 0 || strcmp(operation, "ilike") == 0) {
        char *pattern = value;

        if (column->atttypid != TEXTOID || !pg_newlocale_from_collation(column->attcollation)->deterministic ||
            (strcmp(operation, "ilike") == 0 && !pg_newlocale_from_collation(column->attcollation)->ctype_is_c)) {
            invalid_filter("pattern filter requires an exact byte collation");
        }
        while (*pattern != '\0') {
            if (*pattern == '*') {
                *pattern = '%';
            }
            pattern++;
        }
    }
}

/** A filter term names exactly one checked column, operator and value. Terms combine with AND only. */
static void filter_term(StringInfo json, Relation relation, char *term)
{
    const List *parts = filter_parts(term, '.');
    const FormData_pg_attribute *column;
    const char *name;
    const char *operation;
    char *value;
    ListCell *cell;

    if (list_length(parts) < 3) {
        invalid_filter("a filter term requires column.operator.value");
    }
    name = filter_unquote(linitial(parts));
    operation = lsecond(parts);
    value = lthird(parts);
    /* Value dots are data. The splitter inserts NUL bytes, so restore the rest after the operator. */
    for_each_from(cell, parts, 3)
    {
        char *part = lfirst(cell);
        part[-1] = '.';
    }
    column = rpc_column(relation, name);
    if (strcmp(operation, "is") == 0) {
        operation = filter_is(value, column->atttypid);
    } else if (strcmp(operation, "in") == 0) {
        operation = "eq_any";
    } else {
        operation = filter_operator(operation);
    }
    appendStringInfoString(json, "{\"column\":");
    escape_json(json, name);
    appendStringInfoString(json, ",\"type\":");
    escape_json(json, pg_data_proxy_exact_column_type(RelationGetRelid(relation), column->attnum));
    appendStringInfoString(json, ",\"op\":");
    escape_json(json, operation);
    appendStringInfoString(json, ",\"value\":");
    if (strncmp(operation, "is_", strlen("is_")) == 0) {
        appendStringInfoString(json, "null");
    } else if (strcmp(operation, "eq_any") == 0) {
        filter_array(json, column, value);
    } else {
        filter_pattern(operation, column, value);
        filter_scalar(json, column, value);
    }
    appendStringInfoChar(json, '}');
}

/** Resolve routed context and exact columns under caller authorization. Retain the relation lock. */
Oid pg_data_proxy_rpc_relation(const char *name, ArrayType *groups, const char *column)
{
    const char *schema = rpc_schema();
    const Oid table = RangeVarGetRelid(makeRangeVar(pstrdup(schema), pstrdup(name), -1), AccessShareLock, false);
    Relation relation;
    ArrayIterator iterator;
    Datum group;
    bool isnull;

    if (pg_class_aclcheck(table, GetUserId(), ACL_SELECT) != ACLCHECK_OK) {
        aclcheck_error(ACLCHECK_NO_PRIV, OBJECT_TABLE, get_rel_name(table));
    }
    relation = relation_open(table, NoLock);
    (void)rpc_column(relation, column);
    iterator = array_create_iterator(groups, 0, NULL);
    while (array_iterate(iterator, &group, &isnull)) {
        if (isnull) {
            invalid_filter("group_by cannot contain NULL");
        }
        (void)rpc_column(relation, TextDatumGetCString(group));
    }
    array_free_iterator(iterator);
    relation_close(relation, NoLock);
    return table;
}

/** Parse the supported RPC filter subset into backend-neutral exact predicates, never SQL fragments. */
Jsonb *pg_data_proxy_rpc_predicates(Oid table, const char *filter)
{
    Relation relation = relation_open(table, AccessShareLock);
    StringInfoData json;
    initStringInfo(&json);
    appendStringInfoChar(&json, '[');
    if (filter != NULL && filter[0] != '\0') {
        bool first = true;

        foreach_ptr(char, term, filter_parts(pstrdup(filter), ','))
        {
            if (!first) {
                appendStringInfoChar(&json, ',');
            }
            filter_term(&json, relation, term);
            first = false;
        }
    }
    appendStringInfoChar(&json, ']');
    relation_close(relation, AccessShareLock);
    return DatumGetJsonbP(DirectFunctionCall1(jsonb_in, CStringGetDatum(json.data)));
}
