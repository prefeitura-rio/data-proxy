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
#include "utils/lsyscache.h"
#include "utils/numeric.h"
#include "utils/syscache.h"

PG_FUNCTION_INFO_V1(pg_data_proxy_invalidate_backends);
PG_FUNCTION_INFO_V1(pg_data_proxy_backend_scan_rows);

/** C handlers also identify a library API. Other languages use the ordinary SQL function contract. */
typedef struct BackendHandler {
    const char *name;
    const char *library;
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

/** Resolve a live registry row, then dispatch a bound request to its SQL or library implementation. */
static void backend_execute(const ProxyBackendCall *call)
{
    enum { REGISTRY_HANDLER = 1, REGISTRY_PROTOCOL, REGISTRY_ENABLED, REGISTRY_REQUEST };
    Oid arguments[] = {TEXTOID, JSONBOID};
    Datum values[] = {CStringGetTextDatum(call->name), JsonbPGetDatum(call->request)};
    Jsonb *request;
    BackendHandler handler;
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
    handler = backend_handler(DatumGetObjectId(backend_field(REGISTRY_HANDLER)));
    request = DatumGetJsonbPCopy(backend_field(REGISTRY_REQUEST));
    if (handler.library != NULL) {
        backend_library(call, request, handler.library);
    } else {
        backend_sql(call, request, handler.name);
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
    const Oid owner = pg_data_proxy_extension_owner();
    Oid saved_user;
    int saved_context;

    if (!backend_request(call->request)) {
        return;
    }
    GetUserIdAndSecContext(&saved_user, &saved_context);
    PG_TRY();
    {
        SetUserIdAndSecContext(owner, saved_context | SECURITY_LOCAL_USERID_CHANGE);
        backend_connected(call);
    }
    PG_CATCH();
    {
        SetUserIdAndSecContext(saved_user, saved_context);
        PG_RE_THROW();
    }
    PG_END_TRY();
    SetUserIdAndSecContext(saved_user, saved_context);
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
