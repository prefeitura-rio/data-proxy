#include "postgres.h"
#include "pg_data_proxy.h"
#include "catalog/pg_extension.h"
#include "catalog/pg_type_d.h"
#include "commands/extension.h"
#include "executor/spi.h"
#include "fmgr.h"
#include "lib/stringinfo.h"
#include "miscadmin.h"
#include "utils/builtins.h"
#include "utils/syscache.h"

PG_FUNCTION_INFO_V1(pg_data_proxy_compose_query);

/** These positions belong only to the fixed SPI query below. No caller supplies SQL or column positions. */
enum ComposeColumn {
    COMPOSE_SOURCE = 1,
    COMPOSE_INCLUDE,
    COMPOSE_EXCLUDE,
    COMPOSE_POLICY,
    COMPOSE_SNAPSHOT,
    COMPOSE_META
};

/** Fail rather than return a partial answer from a source that the composer does not support. */
static pg_noreturn void invalid_source(void)
{
    ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE), errmsg("invalid or unavailable plain-scan source")));
}

/** Read required string data from an access selection. SQL values remain literals, never SQL fragments. */
static const char *selection_text(JsonbContainer *selection, const char *name)
{
    JsonbValue value;

    if (getKeyJsonValueFromContainer(selection, name, (int)strlen(name), &value) == NULL || value.type != jbvString) {
        invalid_source();
    }
    return pnstrdup(value.val.string.val, (size_t)value.val.string.len);
}

/** Quote every identifier: DuckDB and PostgreSQL reserve different words. */
static const char *duckdb_identifier(const char *name)
{
    StringInfoData sql;

    initStringInfo(&sql);
    appendStringInfoChar(&sql, '"');
    for (const char *cursor = name; *cursor != '\0'; cursor++) {
        if (*cursor == '"') {
            appendStringInfoChar(&sql, '"');
        }
        appendStringInfoChar(&sql, *cursor);
    }
    appendStringInfoChar(&sql, '"');
    return sql.data;
}

/** A range uses [lower, upper). A remainder also includes NULL, which belongs to no range partition. */
static void compose_selection(StringInfo sql, JsonbContainer *selection)
{
    const char *kind;
    const char *column;

    if (!JsonContainerIsObject(selection)) {
        invalid_source();
    }
    kind = selection_text(selection, "type");
    if (strcmp(kind, "all") == 0) {
        appendStringInfoString(sql, "TRUE");
        return;
    }
    column = duckdb_identifier(selection_text(selection, "column"));
    if (strcmp(kind, "range") == 0) {
        appendStringInfo(sql, "(%s >= %s AND %s < %s)", column, quote_literal_cstr(selection_text(selection, "lower")),
                         column, quote_literal_cstr(selection_text(selection, "upper")));
    } else if (strcmp(kind, "remainder") == 0) {
        appendStringInfo(sql, "(%s IS NULL OR %s < %s OR %s >= %s)", column, column,
                         quote_literal_cstr(selection_text(selection, "start")), column,
                         quote_literal_cstr(selection_text(selection, "end")));
    } else {
        invalid_source();
    }
}

/** An empty include holds no row. An empty exclude removes no row. */
static const char *compose_selections(Jsonb *selections)
{
    StringInfoData sql;

    if (!JB_ROOT_IS_ARRAY(selections)) {
        invalid_source();
    }
    initStringInfo(&sql);
    appendStringInfoString(&sql, "(FALSE");
    for (uint32 index = 0; index < JB_ROOT_COUNT(selections); index++) {
        const JsonbValue *value = getIthJsonbValueFromContainer(&selections->root, index);

        if (value->type != jbvBinary) {
            invalid_source();
        }
        appendStringInfoString(&sql, " OR ");
        compose_selection(&sql, value->val.binary.data);
    }
    appendStringInfoChar(&sql, ')');
    return sql.data;
}

/** The access query guarantees non-NULL values for the structured fields that the composer reads. */
static Datum compose_value(HeapTuple row, int column)
{
    bool isnull;
    const Datum value = SPI_getbinval(row, SPI_tuptable->tupdesc, column, &isnull);

    if (isnull) {
        invalid_source();
    }
    return value;
}

/** The projection comes only from publication metadata, never from a request string. */
static const char *compose_columns(Jsonb *columns)
{
    StringInfoData sql;

    if (!JB_ROOT_IS_ARRAY(columns) || JB_ROOT_COUNT(columns) == 0) {
        invalid_source();
    }
    initStringInfo(&sql);
    for (uint32 index = 0; index < JB_ROOT_COUNT(columns); index++) {
        const JsonbValue *column = getIthJsonbValueFromContainer(&columns->root, index);

        if (column->type != jbvString) {
            invalid_source();
        }
        appendStringInfo(&sql, "%s%s", index == 0 ? "" : ", ",
                         duckdb_identifier(pnstrdup(column->val.string.val, (size_t)column->val.string.len)));
    }
    return sql.data;
}

/** Compose one access row. Parentheses isolate policy from the include and exclude conditions. */
static void compose_source(StringInfo sql, HeapTuple row)
{
    const char *source = SPI_getvalue(row, SPI_tuptable->tupdesc, COMPOSE_SOURCE);
    const char *policy = pg_data_proxy_render_policy(DatumGetJsonbP(compose_value(row, COMPOSE_POLICY)));
    Jsonb *meta = DatumGetJsonbP(compose_value(row, COMPOSE_META));
    const char *schema = selection_text(&meta->root, "schema");
    const char *reference = selection_text(&meta->root, "reference");
    JsonbValue columns_value;
    const char *snapshot = SPI_getvalue(row, SPI_tuptable->tupdesc, COMPOSE_SNAPSHOT);
    const char *columns;
    const char *include = compose_selections(DatumGetJsonbP(compose_value(row, COMPOSE_INCLUDE)));
    const char *exclude = compose_selections(DatumGetJsonbP(compose_value(row, COMPOSE_EXCLUDE)));

    if (getKeyJsonValueFromContainer(&meta->root, "columns", (int)strlen("columns"), &columns_value) == NULL) {
        invalid_source();
    }
    columns = compose_columns(JsonbValueToJsonb(&columns_value));
    if (source == NULL || strcmp(source, "ducklake") != 0 || policy == NULL) {
        invalid_source();
    }
    appendStringInfo(sql, "SELECT %s FROM %s.main.%s", columns, duckdb_identifier(psprintf("dl_%s", schema)),
                     duckdb_identifier(reference));
    if (snapshot != NULL) {
        appendStringInfo(sql, " AT (VERSION => %s)", snapshot);
    }
    appendStringInfo(sql, " WHERE %s AND %s AND NOT coalesce(%s, FALSE)", policy, include, exclude);
}

/** Preserve PostgreSQL dependency ownership rather than trusting the owner of a caller-supplied function. */
static Oid compose_owner(void)
{
    const Oid extension = get_extension_oid("pg_data_proxy", false);
    HeapTuple tuple = SearchSysCache1(EXTENSIONOID, ObjectIdGetDatum(extension));
    Oid owner;

    if (!HeapTupleIsValid(tuple)) {
        elog(ERROR, "pg_data_proxy extension catalog entry is missing");
    }
    owner = ((Form_pg_extension)GETSTRUCT(tuple))->extowner;
    ReleaseSysCache(tuple);
    return owner;
}

/** Resolve access at execution. The result contains no cached claim or policy and survives SPI_finish. */
static const char *compose_access(Oid table)
{
    Oid argument_type = REGCLASSOID;
    Datum argument = ObjectIdGetDatum(table);
    StringInfoData sql;
    const int status =
        SPI_execute_with_args("SELECT a.source, a.include, a.exclude, a.policy, a.snapshot, "
                              "(SELECT jsonb_build_object('schema', m.schema_name, "
                              "'reference', split_part(m.source_table, '.', -1), 'columns', m.column_names) "
                              "FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace "
                              "JOIN data_proxy.meta m ON m.schema_name = n.nspname AND m.table_name = c.relname "
                              "WHERE c.oid = $1) FROM data_proxy.access($1) a",
                              1, &argument_type, &argument, NULL, true, 0);

    if (status != SPI_OK_SELECT) {
        elog(ERROR, "pg_data_proxy access query failed");
    }
    initStringInfo(&sql);
    for (uint64 index = 0; index < SPI_processed; index++) {
        if (index != 0) {
            appendStringInfoString(&sql, " UNION ALL ");
        }
        compose_source(&sql, SPI_tuptable->vals[index]);
    }
    if (sql.len != 0) {
        char *copy = SPI_palloc((Size)sql.len + 1);

        memcpy(copy, sql.data, (size_t)sql.len + 1);
        return copy;
    }
    return NULL;
}

/** Own one SPI connection for access resolution. PostgreSQL unwinds SPI after a propagated execution error. */
static const char *compose_connected(Oid table)
{
    const char *result;

    if (SPI_connect() != SPI_OK_CONNECT) {
        elog(ERROR, "pg_data_proxy composer SPI_connect failed");
    }
    result = compose_access(table);
    SPI_finish();
    return result;
}

/** Keep the elevation narrow and restore it after success, errors and interrupts. */
const char *pg_data_proxy_compose(Oid table)
{
    const Oid owner = compose_owner();
    Oid saved_user;
    int saved_context;
    const char *result = NULL;

    GetUserIdAndSecContext(&saved_user, &saved_context);
    PG_TRY();
    {
        SetUserIdAndSecContext(owner, saved_context | SECURITY_LOCAL_USERID_CHANGE);
        result = compose_connected(table);
    }
    PG_CATCH();
    {
        SetUserIdAndSecContext(saved_user, saved_context);
        PG_RE_THROW();
    }
    PG_END_TRY();
    SetUserIdAndSecContext(saved_user, saved_context);
    return result;
}

/** pg_regress binds this diagnostic explicitly. The extension installs no query-text endpoint. */
Datum pg_data_proxy_compose_query(PG_FUNCTION_ARGS)
{
    const char *query = pg_data_proxy_compose(PG_GETARG_OID(0));

    if (query == NULL) {
        PG_RETURN_NULL();
    }
    PG_RETURN_TEXT_P(cstring_to_text(query));
}
