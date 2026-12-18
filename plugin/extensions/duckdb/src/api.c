#include "postgres.h"
#include "pg_data_proxy_duckdb.h"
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

PG_FUNCTION_INFO_V1(pg_data_proxy_approx_count_distinct);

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
    if (duckdb_core()->column_type(RelationGetRelid(relation), number) == NULL ||
        (attribute->atttypid == TEXTOID && !pg_newlocale_from_collation(attribute->attcollation)->deterministic)) {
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
    escape_json(json, duckdb_core()->bound_text(column->atttypid, datum));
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
    escape_json(json, duckdb_core()->column_type(RelationGetRelid(relation), column->attnum));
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

/** Group output names must be unique and must not collide with the count column. */
static void check_group_name(const char *name, TupleDesc descriptor, int count)
{
    if (strcmp(name, "approx_count_distinct") == 0) {
        invalid_filter("invalid approximate count group");
    }
    for (int prior = 0; prior < count; prior++) {
        if (strcmp(NameStr(TupleDescAttr(descriptor, prior)->attname), name) == 0) {
            invalid_filter("duplicate group_by column");
        }
    }
}

/** Build the record contract and the aggregate request together, so handlers cannot choose output columns. */
static Jsonb *approximate_request(Relation relation, const char *column, ArrayType *groups, int precision,
                                  const char *filter, TupleDesc *descriptor)
{
    const int count = ArrayGetNItems(ARR_NDIM(groups), ARR_DIMS(groups));
    StringInfoData json;
    StringInfoData columns;
    ArrayIterator iterator = array_create_iterator(groups, 0, NULL);
    Datum group;
    bool isnull;
    int index = 0;
    (void)rpc_column(relation, column);
    *descriptor = CreateTemplateTupleDesc(count + 1);
    initStringInfo(&json);
    initStringInfo(&columns);
    appendStringInfoString(&json, "{\"operation\":\"aggregate\",\"aggregate\":{\"group_by\":[");
    while (array_iterate(iterator, &group, &isnull)) {
        const char *name;
        const FormData_pg_attribute *attribute;

        if (isnull) {
            invalid_filter("group_by cannot contain NULL");
        }
        name = TextDatumGetCString(group);
        attribute = rpc_column(relation, name);
        check_group_name(name, *descriptor, index);
        TupleDescCopyEntry(*descriptor, (AttrNumber)(index + 1), RelationGetDescr(relation), attribute->attnum);
        appendStringInfoString(&json, index == 0 ? "{\"column\":" : ",{\"column\":");
        escape_json(&json, name);
        appendStringInfoString(&json, ",\"output\":");
        escape_json(&json, name);
        appendStringInfoChar(&json, '}');
        appendStringInfoString(&columns, index == 0 ? "" : ",");
        appendStringInfoString(&columns, "{\"name\":");
        escape_json(&columns, name);
        appendStringInfoString(&columns, ",\"type\":");
        escape_json(&columns, format_type_with_typemod(attribute->atttypid, attribute->atttypmod));
        appendStringInfoChar(&columns, '}');
        index++;
    }
    array_free_iterator(iterator);
    TupleDescInitEntry(*descriptor, (AttrNumber)(count + 1), "approx_count_distinct", INT8OID, -1, 0);
    appendStringInfoString(&json, "],\"measures\":[{\"function\":\"approx_count_distinct\",\"column\":");
    escape_json(&json, column);
    appendStringInfo(&json,
                     ",\"output\":\"approx_count_distinct\",\"precision\":\"%d\"}]},\"columns\":[%s%s"
                     "{\"name\":\"approx_count_distinct\",\"type\":\"BIGINT\"}],\"predicates\":{\"exact\":[",
                     precision, columns.data, count == 0 ? "" : ",");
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
    appendStringInfoString(&json, "],\"hints\":[]}}");
    return DatumGetJsonbP(DirectFunctionCall1(jsonb_in, CStringGetDatum(json.data)));
}

/** Convert a checked native record to JSONB with PostgreSQL's type-aware serializer. */
static void approximate_results(ReturnSetInfo *result, TupleDesc descriptor, Tuplestorestate *rows)
{
    FmgrInfo convert;
    TupleTableSlot *slot = MakeSingleTupleTableSlot(BlessTupleDesc(descriptor), &TTSOpsMinimalTuple);

    fmgr_info(F_TO_JSONB, &convert);
    convert.fn_expr = (Node *)makeFuncExpr(F_TO_JSONB, JSONBOID, list_make1(makeNullConst(RECORDOID, -1, InvalidOid)),
                                           InvalidOid, InvalidOid, COERCE_EXPLICIT_CALL);
    tuplestore_rescan(rows);
    while (tuplestore_gettupleslot(rows, true, false, slot)) {
        Datum value = FunctionCall1Coll(&convert, InvalidOid, ExecFetchSlotHeapTupleDatum(slot));
        bool isnull = false;

        tuplestore_putvalues(result->setResult, result->setDesc, &value, &isnull);
        ExecClearTuple(slot);
    }
    ExecDropSingleTupleTableSlot(slot);
}

/** Shared RPC entry point. Policy and backend selection use exactly the FDW's owner-protected execution path. */
Datum pg_data_proxy_approx_count_distinct(PG_FUNCTION_ARGS)
{
    enum { DEFAULT_PRECISION = 14, MIN_PRECISION = 4, MAX_PRECISION = 21 };
    ReturnSetInfo *result = castNode(ReturnSetInfo, fcinfo->resultinfo);
    const int precision = PG_ARGISNULL(3) ? DEFAULT_PRECISION : PG_GETARG_INT32(3);
    const char *schema;
    Oid table;
    Relation relation;
    TupleDesc descriptor;
    const Jsonb *work;
    Tuplestorestate *rows;
    uint64 calls;
    ArrayType *groups;

    if (PG_ARGISNULL(0) || PG_ARGISNULL(1) || precision < MIN_PRECISION || precision > MAX_PRECISION) {
        invalid_filter("table, column and precision in 4..21 are required");
    }
    schema = rpc_schema();
    table = RangeVarGetRelid(makeRangeVar(pstrdup(schema), text_to_cstring(PG_GETARG_TEXT_PP(0)), -1), AccessShareLock,
                             false);
    if (pg_class_aclcheck(table, GetUserId(), ACL_SELECT) != ACLCHECK_OK) {
        aclcheck_error(ACLCHECK_NO_PRIV, OBJECT_TABLE, get_rel_name(table));
    }
    relation = relation_open(table, NoLock);
    groups = PG_ARGISNULL(2) ? construct_empty_array(TEXTOID) : PG_GETARG_ARRAYTYPE_P(2);
    work = approximate_request(relation, text_to_cstring(PG_GETARG_TEXT_PP(1)), groups, precision,
                               PG_ARGISNULL(4) ? NULL : text_to_cstring(PG_GETARG_TEXT_PP(4)), &descriptor);
    InitMaterializedSRF(fcinfo, MAT_SRF_USE_EXPECTED_DESC);
    rows = tuplestore_begin_heap(true, false, work_mem);
    calls = duckdb_core()->scan(table, descriptor, rows, work);
    if (calls == 0 && descriptor->natts == 1) {
        Datum zero = Int64GetDatum(0);
        bool isnull = false;

        tuplestore_putvalues(rows, descriptor, &zero, &isnull);
    }
    approximate_results(result, descriptor, rows);
    tuplestore_end(rows);
    relation_close(relation, NoLock);
    PG_RETURN_NULL();
}
