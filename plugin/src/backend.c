#include "postgres.h"
#include "pg_data_proxy.h"
#include "pg_data_proxy_backend.h"
#include "access/htup_details.h"
#include "access/table.h"
#include "access/tableam.h"
#include "catalog/namespace.h"
#include "nodes/makefuncs.h"
#include "utils/rel.h"
#include "utils/snapmgr.h"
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

/** PostgreSQL's loader returns an untyped symbol. Adapt its platform representation to the backend entry-point type. */
static const PgDataProxyBackendApi *backend_api(const char *library)
{
    union {
        void *symbol;
        PgDataProxyBackendEntrypoint backend;
    } entry;
    const PgDataProxyBackendApi *api;

    entry.symbol = load_external_function(library, "pg_data_proxy_backend", true, NULL);
    api = entry.backend();

    if (api == NULL || api->abi_version != PG_DATA_PROXY_BACKEND_ABI_VERSION ||
        api->struct_size != sizeof(PgDataProxyBackendApi) || api->scan == NULL) {
        backend_invalid_request("incompatible backend library API");
    }

    return api;
}

/** Catalog inspection uses table access, not SQL planning, and may inspect a library API without scanning its source.
 */
Jsonb *pg_data_proxy_backend_capabilities(const char *name)
{
    const Oid oid =
        RangeVarGetRelid(makeRangeVar(pstrdup("data_proxy"), pstrdup("backends"), -1), AccessShareLock, false);
    Relation registry = table_open(oid, NoLock);
    TableScanDesc scan = table_beginscan(registry, GetActiveSnapshot(), 0, NULL);
    TupleTableSlot *slot = table_slot_create(registry, NULL);
    const int name_attribute = get_attnum(oid, "name");
    const int capabilities_attribute = get_attnum(oid, "capabilities");
    const int handler_attribute = get_attnum(oid, "handler");
    Jsonb *result = DatumGetJsonbP(DirectFunctionCall1(jsonb_in, CStringGetDatum("{}")));

    while (table_scan_getnextslot(scan, ForwardScanDirection, slot)) {
        bool isnull;
        Datum value = slot_getattr(slot, name_attribute, &isnull);

        if (!isnull && strcmp(TextDatumGetCString(value), name) == 0) {
            value = slot_getattr(slot, capabilities_attribute, &isnull);
            if (isnull) {
                backend_unavailable(name);
            }
            result = DatumGetJsonbPCopy(value);
            value = slot_getattr(slot, handler_attribute, &isnull);
            if (!isnull) {
                const BackendHandler handler = backend_handler(DatumGetObjectId(value));

                if (handler.library != NULL) {
                    (void)backend_api(handler.library);
                }
            }
            break;
        }
        ExecClearTuple(slot);
    }
    ExecDropSingleTupleTableSlot(slot);
    table_endscan(scan);
    table_close(registry, AccessShareLock);
    return result;
}

/** Libraries append directly to the checked result contract. No second row store or copy exists. */
static void backend_library(const ProxyBackendCall *call, Jsonb *request, const char *library)
{
    const PgDataProxyBackendApi *api = backend_api(library);
    const PgDataProxyBackendScan scan = {.request = request, .descriptor = call->descriptor, .rows = call->rows};

    api->scan(&scan);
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
    for (uint64 index = 0; index < SPI_processed; index++) {
        tuplestore_puttuple(call->rows, SPI_tuptable->vals[index]);
    }
}

static JsonbContainer *backend_container(JsonbContainer *object, const char *name)
{
    JsonbValue value;

    if (object == NULL) {
        return NULL;
    }
    if (!JsonContainerIsObject(object)) {
        backend_invalid_request("backend work must be an object");
    }
    if (getKeyJsonValueFromContainer(object, name, (int)strlen(name), &value) == NULL) {
        return NULL;
    }
    if (value.type != jbvBinary) {
        backend_invalid_request("backend work member must be a container");
    }
    return value.val.binary.data;
}

static const char *backend_string(JsonbContainer *object, const char *name)
{
    JsonbValue value;

    if (!JsonContainerIsObject(object) ||
        getKeyJsonValueFromContainer(object, name, (int)strlen(name), &value) == NULL || value.type != jbvString) {
        backend_invalid_request("backend work member must be a string");
    }
    return pnstrdup(value.val.string.val, (size_t)value.val.string.len);
}

static bool backend_predicates_capable(const List *capabilities, JsonbContainer *predicates)
{
    check_stack_depth();
    if (predicates == NULL) {
        return true;
    }
    if (!JsonContainerIsArray(predicates)) {
        backend_invalid_request("backend predicates must be an array");
    }
    for (uint32 index = 0; index < JsonContainerSize(predicates); index++) {
        const JsonbValue *entry = getIthJsonbValueFromContainer(predicates, index);
        JsonbContainer *predicate;
        const char *operation;

        if (entry->type != jbvBinary) {
            backend_invalid_request("backend predicate must be an object");
        }
        predicate = entry->val.binary.data;
        operation = backend_string(predicate, "op");
        if (strcmp(operation, "and") == 0 || strcmp(operation, "or") == 0 || strcmp(operation, "not") == 0) {
            JsonbContainer *args = backend_container(predicate, "args");

            if (args == NULL || !backend_predicates_capable(capabilities, args)) {
                return false;
            }
        } else if (!pg_data_proxy_capable(capabilities, "predicates", backend_string(predicate, "type"), operation)) {
            return false;
        }
    }
    return true;
}

static bool backend_work_capable(const List *capabilities, Jsonb *request)
{
    JsonbContainer *exact = backend_container(backend_container(&request->root, "predicates"), "exact");
    JsonbContainer *arrays[] = {backend_container(&request->root, "order"),
                                backend_container(backend_container(&request->root, "aggregate"), "measures")};
    JsonbValue limit;

    if (!backend_predicates_capable(capabilities, exact)) {
        return false;
    }
    for (size_t category = 0; category < lengthof(arrays); category++) {
        JsonbContainer *array = arrays[category];

        if (array == NULL) {
            continue;
        }
        if (!JsonContainerIsArray(array)) {
            backend_invalid_request("backend work list must be an array");
        }
        for (uint32 index = 0; index < JsonContainerSize(array); index++) {
            const JsonbValue *entry = getIthJsonbValueFromContainer(array, index);
            JsonbContainer *item;

            if (entry->type != jbvBinary) {
                backend_invalid_request("backend work item must be an object");
            }
            item = entry->val.binary.data;
            if (!pg_data_proxy_capable(capabilities, category == 0 ? "order" : "aggregates",
                                       category == 0 ? backend_string(item, "type") : NULL,
                                       category == 0 ? "C" : backend_string(item, "function"))) {
                return false;
            }
        }
    }
    return getKeyJsonValueFromContainer(&request->root, "limit", (int)strlen("limit"), &limit) == NULL ||
           pg_data_proxy_capable(capabilities, "limit", NULL, NULL);
}

/** Resolve a live registry row before any selected backend starts execution. */
static BackendHandler backend_resolve(const ProxyBackendCall *call)
{
    enum { REGISTRY_HANDLER = 1, REGISTRY_PROTOCOL, REGISTRY_ENABLED, REGISTRY_REQUEST, REGISTRY_CAPABILITIES };
    Oid arguments[] = {TEXTOID, JSONBOID};
    Datum values[] = {CStringGetTextDatum(call->name), JsonbPGetDatum(call->request)};
    Jsonb *request;
    BackendHandler handler;
    int status;

    status = SPI_execute_with_args(
        "SELECT handler::oid, protocol, enabled, $2 || jsonb_build_object('options', options), capabilities "
        "FROM data_proxy.backends WHERE name = $1",
        2, arguments, values, NULL, true, 1);
    if (status != SPI_OK_SELECT || SPI_processed != 1) {
        backend_unavailable(call->name);
    }
    if (DatumGetInt32(backend_field(REGISTRY_PROTOCOL)) != 1 || !DatumGetBool(backend_field(REGISTRY_ENABLED))) {
        backend_unavailable(call->name);
    }
    if (!backend_work_capable(list_make1(DatumGetJsonbP(backend_field(REGISTRY_CAPABILITIES))), call->request)) {
        ereport(ERROR, (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                        errmsg("backend %s does not declare the requested work", call->name)));
    }
    request = DatumGetJsonbPCopy(backend_field(REGISTRY_REQUEST));
    handler = backend_handler(DatumGetObjectId(backend_field(REGISTRY_HANDLER)));
    handler.request = request;
    return handler;
}

/** Recheck the registry at dispatch, including after a previous handler returns. */
static void backend_execute(const ProxyBackendCall *call)
{
    const BackendHandler handler = backend_resolve(call);

    if (handler.library != NULL) {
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
        "SELECT a.backend, jsonb_build_object('version', 1, 'request_id', gen_random_uuid()::text, 'operation', "
        "'scan', "
        "'table', (SELECT jsonb_build_object('schema', schema_name, 'name', table_name, 'source', source_table, "
        "'settings', settings) FROM "
        "m), "
        "'columns', (SELECT jsonb_agg(jsonb_build_object('name', p.attname, 'type', "
        "coalesce((SELECT o.option_value FROM pg_options_to_table(p.attfdwoptions) o "
        "WHERE o.option_name = 'source_type'), format_type(p.atttypid, p.atttypmod))) ORDER BY p.attnum) "
        "FROM pg_attribute p WHERE p.attrelid = $1 AND p.attnum > 0 AND NOT p.attisdropped), "
        "'policy', a.policy, "
        "'sources', jsonb_agg(jsonb_build_object('name', a.source, 'reference', a.reference, "
        "'include', a.include, 'exclude', a.exclude) ORDER BY a.ordinality)) "
        "FROM data_proxy.access($1) WITH ORDINALITY a "
        "GROUP BY a.backend, a.policy ORDER BY min(a.ordinality)";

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
static List *table_connected(Oid table, TupleDesc descriptor, Tuplestorestate *rows, const Jsonb *work)
{
    MemoryContext caller = CurrentMemoryContext;
    List *requests;
    List *reports = NIL;

    if (SPI_connect() != SPI_OK_CONNECT) {
        backend_spi_failed();
    }
    requests = table_requests(table);
    foreach_ptr(ProxyBackendCall, call, requests)
    {
        if (work != NULL) {
            call->request =
                DatumGetJsonbP(DirectFunctionCall2(jsonb_concat, JsonbPGetDatum(call->request), JsonbPGetDatum(work)));
        }
        (void)backend_resolve(call);
    }
    foreach_ptr(ProxyBackendCall, call, requests)
    {
        const int64 before = tuplestore_tuple_count(rows);
        ProxyBackendReport *report;
        MemoryContext previous;

        CHECK_FOR_INTERRUPTS();
        call->descriptor = descriptor;
        call->rows = rows;
        backend_execute(call);
        previous = MemoryContextSwitchTo(caller);
        report = palloc(sizeof(*report));
        report->name = pstrdup(call->name);
        report->rows = tuplestore_tuple_count(rows) - before;
        report->request = DatumGetJsonbPCopy(JsonbPGetDatum(call->request));
        reports = lappend(reports, report);
        MemoryContextSwitchTo(previous);
    }
    SPI_finish();
    return reports;
}

/** Keep one owner switch around access resolution and all selected backends. */
static List *table_scan(Oid table, TupleDesc descriptor, Tuplestorestate *rows, const Jsonb *work)
{
    const ProxyOwnerContext context = pg_data_proxy_save_context();
    List *reports = NIL;

    PG_TRY();
    {
        pg_data_proxy_enter_owner(&context);
        reports = table_connected(table, descriptor, rows, work);
    }
    PG_CATCH();
    {
        pg_data_proxy_restore_context(&context);
        PG_RE_THROW();
    }
    PG_END_TRY();
    pg_data_proxy_restore_context(&context);
    return reports;
}

/** Ordinary FDW scans may execute any trusted registered backend. */
List *pg_data_proxy_table_scan(Oid table, TupleDesc descriptor, Tuplestorestate *rows, const Jsonb *work)
{
    return table_scan(table, descriptor, rows, work);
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
