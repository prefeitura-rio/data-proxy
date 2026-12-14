#include "postgres.h"
#include "pg_data_proxy.h"
#include "pg_data_proxy_backend.h"
#include "access/htup_details.h"
#include "catalog/pg_extension.h"
#include "catalog/pg_language_d.h"
#include "catalog/pg_proc.h"
#include "catalog/pg_type_d.h"
#include "commands/extension.h"
#include "commands/trigger.h"
#include "executor/executor.h"
#include "executor/spi.h"
#include "fmgr.h"
#include "funcapi.h"
#include "lib/stringinfo.h"
#include "miscadmin.h"
#include "utils/builtins.h"
#include "utils/fmgrprotos.h"
#include "utils/inval.h"
#include "utils/guc.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"
#include "utils/numeric.h"
#include "utils/portal.h"
#include "utils/syscache.h"

PG_FUNCTION_INFO_V1(pg_data_proxy_invalidate_backends);
PG_FUNCTION_INFO_V1(pg_data_proxy_backend_scan_rows);

/** C handlers also identify a library API. Other languages use the ordinary SQL function contract. */
typedef struct BackendHandler {
    const char *name;
    const char *library;
    Jsonb *request;
} BackendHandler;

/** Preserve an internal SPI failure instead of silently retaining stale plans. */
static pg_noreturn void backend_spi_failed(void)
{
    elog(ERROR, "pg_data_proxy backend SPI operation failed");
}

/** Invalidate cached foreign-table plans through PostgreSQL relcache messages. */
static void invalidate_foreign_tables(void)
{
    const int attribute = 1;

    if (SPI_connect() != SPI_OK_CONNECT) {
        backend_spi_failed();
    }

    if (SPI_execute("SELECT t.ftrelid FROM pg_foreign_table t "
                    "JOIN pg_foreign_server s ON s.oid = t.ftserver "
                    "JOIN pg_foreign_data_wrapper w ON w.oid = s.srvfdw WHERE w.fdwname = 'pg_data_proxy'",
                    true, 0) != SPI_OK_SELECT) {
        backend_spi_failed();
    }

    for (uint64 index = 0; index < SPI_processed; index++) {
        bool isnull;
        const Datum relation = SPI_getbinval(SPI_tuptable->vals[index], SPI_tuptable->tupdesc, attribute, &isnull);

        if (!isnull) {
            CacheInvalidateRelcacheByRelid(DatumGetObjectId(relation));
        }
    }
    SPI_finish();
}

/** Only a registry statement trigger may request invalidation. */
Datum pg_data_proxy_invalidate_backends(PG_FUNCTION_ARGS)
{
    if (!CALLED_AS_TRIGGER(fcinfo)) {
        elog(ERROR, "backend invalidation requires a registry trigger");
    }
    invalidate_foreign_tables();
    PG_RETURN_POINTER(NULL);
}

/** Resolve the authoritative extension owner, never an owner named by a backend request. */
Oid pg_data_proxy_extension_owner(void)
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

/** Save all state before PG_TRY, so an error during elevation can still restore the caller. */
ProxyOwnerContext pg_data_proxy_save_context(void)
{
    ProxyOwnerContext context;

    GetUserIdAndSecContext(&context.user, &context.security);
    context.guc_level = NewGUCNestLevel();
    return context;
}

/** Exclude caller-owned schemas from privileged SQL name resolution. Call only inside the saved PG_TRY block. */
void pg_data_proxy_enter_owner(const ProxyOwnerContext *context)
{
    SetUserIdAndSecContext(pg_data_proxy_extension_owner(), context->security | SECURITY_LOCAL_USERID_CHANGE);
    set_config_option("search_path", "pg_catalog, pg_temp", PGC_USERSET, PGC_S_SESSION, GUC_ACTION_SAVE, true, 0,
                      false);
}

/** Restore privileges first, then unwind owner GUC changes on success, errors and interrupts. */
void pg_data_proxy_restore_context(const ProxyOwnerContext *context)
{
    SetUserIdAndSecContext(context->user, context->security);
    AtEOXact_GUC(false, context->guc_level);
}

/** Keep malformed requests distinct from unavailable handlers and backend execution errors. */
static pg_noreturn void backend_invalid_request(const char *message)
{
    ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE), errmsg("%s", message)));
}

/** Reject a result before copying incompatible tuples into the caller's store. */
static pg_noreturn void backend_wrong_shape(const char *message)
{
    ereport(ERROR, (errcode(ERRCODE_DATATYPE_MISMATCH), errmsg("%s", message)));
}

/** Only protocol 1 is defined. Do not round a fractional version or accept a string in place of a JSON number. */
static bool backend_request(Jsonb *request)
{
    JsonbValue version;
    JsonbValue policy;

    if (!JB_ROOT_IS_OBJECT(request) ||
        getKeyJsonValueFromContainer(&request->root, "version", (int)strlen("version"), &version) == NULL ||
        version.type != jbvNumeric ||
        !DatumGetBool(DirectFunctionCall2(numeric_eq, NumericGetDatum(version.val.numeric),
                                          NumericGetDatum(int64_to_numeric(1))))) {
        backend_invalid_request("unsupported backend request protocol");
    }

    if (getKeyJsonValueFromContainer(&request->root, "policy", (int)strlen("policy"), &policy) == NULL ||
        policy.type == jbvNull) {
        return false;
    }

    if (policy.type != jbvBinary || !JsonContainerIsObject(policy.val.binary.data)) {
        backend_invalid_request("backend policy must be an object");
    }
    return true;
}

/** Fail closed for a disabled backend, a dropped handler or an invalid registry entry. */
static pg_noreturn void backend_unavailable(const char *name)
{
    ereport(ERROR, (errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE), errmsg("backend %s is unavailable", name)));
}

/** The fixed registry query returns handler, protocol, enabled, and a request with authoritative options. */
static Datum backend_field(int column)
{
    bool isnull;
    const Datum value = SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, column, &isnull);

    if (isnull) {
        backend_unavailable("registry entry");
    }
    return value;
}

/** Recheck the callable contract, because ALTER FUNCTION can change an already registered handler. */
static BackendHandler backend_handler(Oid function)
{
    HeapTuple tuple = SearchSysCache1(PROCOID, ObjectIdGetDatum(function));
    Form_pg_proc handler;
    BackendHandler resolved = {.name = NULL, .library = NULL};

    if (!HeapTupleIsValid(tuple)) {
        backend_unavailable("registered handler");
    }

    handler = (Form_pg_proc)GETSTRUCT(tuple);

    if (strcmp(get_namespace_name(handler->pronamespace), "backends") != 0 ||
        handler->proowner != pg_data_proxy_extension_owner() || handler->prokind != PROKIND_FUNCTION ||
        handler->provolatile != PROVOLATILE_STABLE || handler->pronargs != 1 ||
        handler->proargtypes.values[0] != JSONBOID || !handler->proretset || handler->prorettype != RECORDOID) {
        ReleaseSysCache(tuple);
        backend_unavailable("registered handler");
    }

    resolved.name = quote_qualified_identifier(get_namespace_name(handler->pronamespace), NameStr(handler->proname));

    if (handler->prolang == ClanguageId) {
        resolved.library = TextDatumGetCString(SysCacheGetAttrNotNull(PROCOID, tuple, Anum_pg_proc_probin));
    }

    ReleaseSysCache(tuple);
    return resolved;
}

/** The trusted plan supplies names and PostgreSQL types. Backend SQL cannot alter this result declaration. */
static const char *backend_query(const char *handler, TupleDesc descriptor)
{
    StringInfoData sql;

    initStringInfo(&sql);
    appendStringInfo(&sql, "SELECT * FROM %s($1) AS t(", handler);

    for (int index = 0; index < descriptor->natts; index++) {
        Form_pg_attribute column = TupleDescAttr(descriptor, index);

        if (column->attisdropped) {
            ereport(ERROR, (errcode(ERRCODE_DATATYPE_MISMATCH),
                            errmsg("backend result descriptor contains a dropped column")));
        }

        appendStringInfo(&sql, "%s%s %s", index == 0 ? "" : ", ", quote_identifier(NameStr(column->attname)),
                         format_type_with_typemod(column->atttypid, column->atttypmod));
    }

    appendStringInfoChar(&sql, ')');
    return sql.data;
}

/** Check the actual SPI descriptor before copying rows into the caller's result store. */
static void backend_shape(TupleDesc actual, const ProxyBackendCall *call)
{
    if (actual == NULL || actual->natts != call->descriptor->natts) {
        backend_wrong_shape("backend returned the wrong number of columns");
    }

    for (int index = 0; index < actual->natts; index++) {
        const FormData_pg_attribute *column = TupleDescAttr(actual, index);
        const FormData_pg_attribute *target = TupleDescAttr(call->descriptor, index);

        if (column->atttypid != target->atttypid || column->atttypmod != target->atttypmod ||
            strcmp(NameStr(column->attname), NameStr(target->attname)) != 0) {
            backend_wrong_shape("backend returned an incompatible column");
        }
    }
}

/** PostgreSQL's loader returns an untyped symbol. Adapt its platform representation to the backend entry-point type. */
static const ProxyBackendApi *backend_api(const char *library)
{
    union {
        void *symbol;
        ProxyBackendEntrypoint backend;
    } entry;
    const ProxyBackendApi *api;

    entry.symbol = load_external_function(library, "data_proxy_backend", true, NULL);
    api = entry.backend();

    if (api == NULL || api->abi_version != PROXY_BACKEND_ABI_VERSION || api->struct_size != sizeof(ProxyBackendApi) ||
        api->scan == NULL) {
        backend_invalid_request("incompatible backend library API");
    }

    return api;
}

/** Consume a library result only after its descriptor matches the trusted plan. */
static void backend_library(const ProxyBackendCall *call, Jsonb *request, const char *library)
{
    const ProxyBackendApi *api = backend_api(library);
    const ProxyBackendResult result = api->scan(request);
    TupleTableSlot *slot;

    backend_shape(result.descriptor, call);

    if (result.rows == NULL) {
        backend_wrong_shape("backend library returned no row store");
    }

    slot = MakeSingleTupleTableSlot(result.descriptor, &TTSOpsMinimalTuple);

    while (tuplestore_gettupleslot(result.rows, true, false, slot)) {
        CHECK_FOR_INTERRUPTS();
        tuplestore_puttupleslot(call->rows, slot);
        ExecClearTuple(slot);
    }

    ExecDropSingleTupleTableSlot(slot);
    tuplestore_end(result.rows);
    FreeTupleDesc(result.descriptor);
}

/** Execute a SQL handler with one bound JSONB request. PostgreSQL checks the record against the column declaration. */
static void backend_sql(const ProxyBackendCall *call, const Jsonb *request, const char *handler)
{
    Oid request_type = JSONBOID;
    Datum argument = JsonbPGetDatum(request);
    const char *query = backend_query(handler, call->descriptor);
    const int status = SPI_execute_with_args(query, 1, &request_type, &argument, NULL, true, 0);

    if (status != SPI_OK_SELECT) {
        backend_unavailable(call->name);
    }
    backend_shape(SPI_tuptable->tupdesc, call);
    for (uint64 index = 0; index < SPI_processed; index++) {
        tuplestore_puttuple(call->rows, SPI_tuptable->vals[index]);
    }
}

/** Attach only owner-published metadata. A backend request never supplies a catalog URL or data path. */
static void backend_attach(const Jsonb *request)
{
    Oid type = JSONBOID;
    Datum argument = JsonbPGetDatum(request);
    const char *attach;
    Oid text_type = TEXTOID;
    Datum statement;

    if (SPI_execute_with_args(
            "SELECT format('ATTACH IF NOT EXISTS %L AS %I (DATA_PATH %L, METADATA_SCHEMA %L, READ_ONLY)', "
            "'ducklake:ducklake_catalog', 'dl_' || schema_name, data_path, schema_name) FROM data_proxy.meta "
            "WHERE schema_name = $1 -> 'table' ->> 'schema' AND table_name = $1 -> 'table' ->> 'name'",
            1, &type, &argument, NULL, true, 1) != SPI_OK_SELECT ||
        SPI_processed != 1) {
        backend_unavailable("duckdb metadata");
    }
    attach = SPI_getvalue(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1);
    if (attach == NULL) {
        backend_unavailable("duckdb metadata");
    }
    statement = CStringGetTextDatum(attach);
    if (SPI_execute("SELECT duckdb.raw_query('LOAD httpfs; LOAD postgres_scanner; LOAD ducklake')", true, 0) !=
            SPI_OK_SELECT ||
        SPI_execute_with_args("SELECT duckdb.raw_query($1)", 1, &text_type, &statement, NULL, true, 0) !=
            SPI_OK_SELECT) {
        backend_unavailable("duckdb attachment");
    }
}

/** Validate only explicit pins, without creating a persistent or temporary DuckDB view. */
static void backend_snapshot(const Jsonb *request)
{
    Oid type = JSONBOID;
    Datum argument = JsonbPGetDatum(request);
    const char *composed;
    const char *count;

    if (SPI_execute_with_args("SELECT format('SELECT count(*) AS n FROM %I.snapshots() WHERE snapshot_id = %s', "
                              "'dl_' || ($1 -> 'table' ->> 'schema'), ($1 ->> 'snapshot')::bigint) "
                              "WHERE $1 ->> 'snapshot' IS NOT NULL",
                              1, &type, &argument, NULL, true, 1) != SPI_OK_SELECT) {
        backend_spi_failed();
    }
    if (SPI_processed == 0) {
        return;
    }
    composed = SPI_getvalue(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1);
    if (composed == NULL ||
        SPI_execute(psprintf("SELECT r['n']::bigint FROM duckdb.query(%s) r", quote_literal_cstr(composed)), true, 1) !=
            SPI_OK_SELECT ||
        SPI_processed != 1) {
        backend_unavailable("duckdb snapshot metadata");
    }
    count = SPI_getvalue(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1);
    if (count == NULL) {
        backend_unavailable("duckdb snapshot metadata");
    }
    if (strcmp(count, "0") == 0) {
        ereport(ERROR, (errcode(MAKE_SQLSTATE('P', 'T', '4', '0', '4')), errmsg("requested snapshot does not exist")));
    }
}

/** Apply PostgreSQL input functions and typmods outside DuckDB, with bounded conversion memory per row. */
static void backend_text_rows(const ProxyBackendCall *call, Portal cursor)
{
    AttInMetadata *input = TupleDescGetAttInMetadata(call->descriptor);
    char **values = palloc0_array(char *, (Size)call->descriptor->natts);
    MemoryContext row_context =
        AllocSetContextCreate(CurrentMemoryContext, "pg_data_proxy conversion", ALLOCSET_SMALL_SIZES);

    for (;;) {
        SPI_cursor_fetch(cursor, true, PG_DATA_PROXY_FETCH_ROWS);
        if (SPI_processed == 0) {
            SPI_freetuptable(SPI_tuptable);
            break;
        }
        if (SPI_tuptable == NULL || SPI_tuptable->tupdesc->natts != call->descriptor->natts) {
            backend_wrong_shape("duckdb returned the wrong number of columns");
        }
        for (uint64 index = 0; index < SPI_processed; index++) {
            MemoryContext previous = MemoryContextSwitchTo(row_context);
            HeapTuple tuple;

            CHECK_FOR_INTERRUPTS();
            for (int column = 0; column < call->descriptor->natts; column++) {
                values[column] = SPI_getvalue(SPI_tuptable->vals[index], SPI_tuptable->tupdesc, column + 1);
            }
            tuple = BuildTupleFromCStrings(input, values);
            tuplestore_puttuple(call->rows, tuple);
            MemoryContextSwitchTo(previous);
            MemoryContextReset(row_context);
        }
        SPI_freetuptable(SPI_tuptable);
    }
    MemoryContextDelete(row_context);
}

/** Source types come from the published column options, not from DuckDB's text serialization. */
static const char *backend_column_type(Jsonb *request, int index)
{
    JsonbValue columns;
    JsonbValue type;
    const JsonbValue *column;

    if (getKeyJsonValueFromContainer(&request->root, "columns", (int)strlen("columns"), &columns) == NULL ||
        columns.type != jbvBinary || !JsonContainerIsArray(columns.val.binary.data)) {
        backend_invalid_request("backend columns must be an array");
    }
    column = getIthJsonbValueFromContainer(columns.val.binary.data, (uint32)index);
    if (column == NULL || column->type != jbvBinary || !JsonContainerIsObject(column->val.binary.data) ||
        getKeyJsonValueFromContainer(column->val.binary.data, "type", (int)strlen("type"), &type) == NULL ||
        type.type != jbvString) {
        backend_invalid_request("backend column requires a source type");
    }
    return pnstrdup(type.val.string.val, (size_t)type.val.string.len);
}

/** Widen a FLOAT before text output, so its short FLOAT representation does not change the DOUBLE value. */
static const char *backend_column_cast(const char *source, Oid target)
{
    if (target == JSONBOID) {
        return "::json";
    }
    if (target == FLOAT8OID && (pg_strcasecmp(source, "FLOAT") == 0 || pg_strcasecmp(source, "REAL") == 0 ||
                                pg_strcasecmp(source, "FLOAT4") == 0)) {
        return "::double precision";
    }
    return "";
}

/** DuckDB returns text. PostgreSQL, not DuckDB's SQL translator, owns casts such as jsonb and typmods. */
static void backend_duckdb(const ProxyBackendCall *call, Jsonb *request)
{
    const char *composed = pg_data_proxy_compose_request(request);
    StringInfoData sql;
    Portal cursor;

    initStringInfo(&sql);
    appendStringInfoString(&sql, "SELECT ");
    for (int index = 0; index < call->descriptor->natts; index++) {
        const FormData_pg_attribute *column = TupleDescAttr(call->descriptor, index);

        if (column->attisdropped) {
            backend_wrong_shape("backend result descriptor contains a dropped column");
        }
        appendStringInfo(&sql, "%sr[%s]%s::text AS %s", index == 0 ? "" : ", ",
                         quote_literal_cstr(NameStr(column->attname)),
                         backend_column_cast(backend_column_type(request, index), column->atttypid),
                         quote_identifier(NameStr(column->attname)));
    }
    /* pg_duckdb infers its row type from a literal query at plan time, not a bound parameter. */
    appendStringInfo(&sql, " FROM duckdb.query(%s) r", quote_literal_cstr(composed));
    backend_attach(request);
    backend_snapshot(request);
    cursor = SPI_cursor_open_with_args(NULL, sql.data, 0, NULL, NULL, NULL, true, 0);
    if (cursor == NULL || cursor->tupDesc == NULL) {
        backend_unavailable("duckdb");
    }
    backend_text_rows(call, cursor);
    SPI_cursor_close(cursor);
}

/** Resolve a live registry row before any selected backend starts execution. */
static BackendHandler backend_resolve(const ProxyBackendCall *call)
{
    enum { REGISTRY_HANDLER = 1, REGISTRY_PROTOCOL, REGISTRY_ENABLED, REGISTRY_REQUEST };
    Oid arguments[] = {TEXTOID, JSONBOID};
    Datum values[] = {CStringGetTextDatum(call->name), JsonbPGetDatum(call->request)};
    Jsonb *request;
    BackendHandler handler = {.name = NULL, .library = NULL, .request = NULL};
    int status;

    status =
        SPI_execute_with_args("SELECT handler::oid, protocol, enabled, $2 || jsonb_build_object('options', options) "
                              "FROM data_proxy.backends WHERE name = $1",
                              2, arguments, values, NULL, true, 1);
    if (status != SPI_OK_SELECT || SPI_processed != 1) {
        backend_unavailable(call->name);
    }
    if (DatumGetInt32(backend_field(REGISTRY_PROTOCOL)) != 1 || !DatumGetBool(backend_field(REGISTRY_ENABLED))) {
        backend_unavailable(call->name);
    }
    request = DatumGetJsonbPCopy(backend_field(REGISTRY_REQUEST));
    if (strcmp(call->name, "duckdb") != 0) {
        handler = backend_handler(DatumGetObjectId(backend_field(REGISTRY_HANDLER)));
    }
    handler.request = request;
    return handler;
}

/** Recheck the registry at dispatch, including after a previous handler returns. */
static void backend_execute(const ProxyBackendCall *call)
{
    const BackendHandler handler = backend_resolve(call);

    if (strcmp(call->name, "duckdb") == 0) {
        backend_duckdb(call, handler.request);
    } else if (handler.library != NULL) {
        backend_library(call, handler.request, handler.library);
    } else {
        backend_sql(call, handler.request, handler.name);
    }
}

/** Own the SPI lifetime separately from the privilege switch. PostgreSQL unwinds SPI on a propagated error. */
static void backend_connected(const ProxyBackendCall *call)
{
    if (SPI_connect() != SPI_OK_CONNECT) {
        backend_spi_failed();
    }
    backend_execute(call);
    SPI_finish();
}

/** Claims and policy belong to the request. Only execution privileges switch to the extension owner. */
void pg_data_proxy_backend_scan(const ProxyBackendCall *call)
{
    ProxyOwnerContext context;

    if (!backend_request(call->request)) {
        return;
    }
    context = pg_data_proxy_save_context();
    PG_TRY();
    {
        pg_data_proxy_enter_owner(&context);
        backend_connected(call);
    }
    PG_CATCH();
    {
        pg_data_proxy_restore_context(&context);
        PG_RE_THROW();
    }
    PG_END_TRY();
    pg_data_proxy_restore_context(&context);
}

/** Group authorized sources before invoking a backend. Copy requests before nested SPI replaces its result table. */
static List *table_requests(Oid table)
{
    Oid type = REGCLASSOID;
    Datum argument = ObjectIdGetDatum(table);
    List *requests = NIL;
    const char *query =
        "WITH m AS MATERIALIZED (SELECT m.* FROM data_proxy.meta m "
        "JOIN pg_namespace n ON n.nspname = m.schema_name "
        "JOIN pg_class c ON c.relnamespace = n.oid AND c.relname = m.table_name WHERE c.oid = $1) "
        "SELECT a.backend, jsonb_build_object('version', 1, 'operation', 'scan', "
        "'table', (SELECT jsonb_build_object('schema', schema_name, 'name', table_name, 'source', source_table) FROM "
        "m), "
        "'columns', (SELECT jsonb_agg(jsonb_build_object('name', p.attname, 'type', "
        "coalesce((SELECT o.option_value FROM pg_options_to_table(p.attfdwoptions) o "
        "WHERE o.option_name = 'source_type'), format_type(p.atttypid, p.atttypmod))) ORDER BY p.attnum) "
        "FROM pg_attribute p WHERE p.attrelid = $1 AND p.attnum > 0 AND NOT p.attisdropped), "
        "'policy', a.policy, 'snapshot', a.snapshot::text, "
        "'sources', jsonb_agg(jsonb_build_object('name', a.source, 'reference', a.reference, "
        "'include', a.include, 'exclude', a.exclude) ORDER BY a.ordinality)) "
        "FROM data_proxy.access($1) WITH ORDINALITY a "
        "GROUP BY a.backend, a.policy, a.snapshot ORDER BY min(a.ordinality)";

    if (SPI_execute_with_args(query, 1, &type, &argument, NULL, true, 0) != SPI_OK_SELECT) {
        backend_spi_failed();
    }
    for (uint64 index = 0; index < SPI_processed; index++) {
        bool isnull;
        const Datum value = SPI_getbinval(SPI_tuptable->vals[index], SPI_tuptable->tupdesc, 2, &isnull);
        ProxyBackendCall *call = palloc0(sizeof(*call));

        if (isnull) {
            backend_spi_failed();
        }
        call->name = SPI_getvalue(SPI_tuptable->vals[index], SPI_tuptable->tupdesc, 1);
        call->request = DatumGetJsonbPCopy(value);
        if (call->name == NULL) {
            backend_spi_failed();
        }
        requests = lappend(requests, call);
    }
    return requests;
}

/** Own the SPI lifetime for access resolution and all selected backends. */
static void table_connected(Oid table, TupleDesc descriptor, Tuplestorestate *rows)
{
    List *requests;

    if (SPI_connect() != SPI_OK_CONNECT) {
        backend_spi_failed();
    }
    requests = table_requests(table);
    foreach_ptr(const ProxyBackendCall, call, requests)
    {
        (void)backend_resolve(call);
    }
    foreach_ptr(ProxyBackendCall, call, requests)
    {
        CHECK_FOR_INTERRUPTS();
        call->descriptor = descriptor;
        call->rows = rows;
        backend_execute(call);
    }
    SPI_finish();
}

/** Keep one owner switch around access resolution and all selected backends. */
void pg_data_proxy_table_scan(Oid table, TupleDesc descriptor, Tuplestorestate *rows)
{
    const ProxyOwnerContext context = pg_data_proxy_save_context();

    PG_TRY();
    {
        pg_data_proxy_enter_owner(&context);
        table_connected(table, descriptor, rows);
    }
    PG_CATCH();
    {
        pg_data_proxy_restore_context(&context);
        PG_RE_THROW();
    }
    PG_END_TRY();
    pg_data_proxy_restore_context(&context);
}

/** pg_regress installs this binding explicitly. The extension exposes no direct backend-scan SQL endpoint. */
Datum pg_data_proxy_backend_scan_rows(PG_FUNCTION_ARGS)
{
    const ReturnSetInfo *result = castNode(ReturnSetInfo, fcinfo->resultinfo);
    ProxyBackendCall call;

    if (PG_ARGISNULL(0) || PG_ARGISNULL(1)) {
        ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE), errmsg("backend name and request are required")));
    }
    InitMaterializedSRF(fcinfo, MAT_SRF_USE_EXPECTED_DESC);
    call = (ProxyBackendCall){.name = text_to_cstring(PG_GETARG_TEXT_PP(0)),
                              .request = PG_GETARG_JSONB_P(1),
                              .descriptor = result->setDesc,
                              .rows = result->setResult};
    pg_data_proxy_backend_scan(&call);
    PG_RETURN_NULL();
}
