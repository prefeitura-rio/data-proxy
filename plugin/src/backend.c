#include "postgres.h"
#include "pg_data_proxy.h"
#include "pg_data_proxy_backend.h"
#include "access/htup_details.h"
#include "access/xact.h"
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
#include "executor/tstoreReceiver.h"
#include "tcop/pquery.h"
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
    Oid function;
    const char *name;
    const char *library;
    Jsonb *request;
} BackendHandler;

/** Preserve an internal SPI failure instead of silently retaining stale plans. */
static pg_noreturn void backend_spi_failed(const char *phase)
{
    elog(ERROR, "pg_data_proxy backend SPI operation failed during %s", phase);
}

/** Invalidate cached foreign-table plans through PostgreSQL relcache messages. */
static void invalidate_foreign_tables(void)
{
    const int attribute = 1;

    if (SPI_connect() != SPI_OK_CONNECT) {
        backend_spi_failed(__func__);
    }

    if (SPI_execute("SELECT t.ftrelid FROM pg_foreign_table t "
                    "JOIN pg_foreign_server s ON s.oid = t.ftserver "
                    "JOIN pg_foreign_data_wrapper w ON w.oid = s.srvfdw WHERE w.fdwname = 'pg_data_proxy'",
                    true, 0) != SPI_OK_SELECT) {
        backend_spi_failed(__func__);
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
    BackendHandler resolved = {.function = function, .name = NULL, .library = NULL};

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
        api->struct_size != sizeof(PgDataProxyBackendApi) || api->open == NULL || api->fetch == NULL ||
        api->close == NULL) {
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

typedef struct SqlBackendScan {
    const char *handler;
    const char *portal;
    MemoryContext context;
    DestReceiver *receiver;
} SqlBackendScan;

static void sql_open(PgDataProxyBackendScan *scan)
{
    SqlBackendScan *state = scan->state;
    MemoryContext context = CurrentMemoryContext;
    Portal cursor;

    if (SPI_connect() != SPI_OK_CONNECT) {
        backend_spi_failed(__func__);
    }
    cursor = SPI_cursor_open_with_args(NULL, backend_query(state->handler, scan->descriptor), 1, &(Oid){JSONBOID},
                                       &(Datum){JsonbPGetDatum(scan->request)}, NULL, true, 0);
    if (cursor == NULL) {
        backend_unavailable(state->handler);
    }
    cursor->visible = false;
    MemoryContextSwitchTo(context);
    state->portal = pstrdup(cursor->name);
    state->context = context;
    state->receiver = CreateTuplestoreDestReceiver();
    SPI_finish();
}

static bool sql_fetch(const PgDataProxyBackendScan *scan, Tuplestorestate *rows, int max_rows)
{
    SqlBackendScan *state = scan->state;
    Portal cursor;
    uint64 count;

    if (SPI_connect() != SPI_OK_CONNECT) {
        backend_spi_failed(__func__);
    }
    cursor = SPI_cursor_find(state->portal);
    if (cursor == NULL) {
        ereport(ERROR, (errcode(ERRCODE_INVALID_CURSOR_NAME), errmsg("SQL backend cursor is unavailable")));
    }
    SetTuplestoreDestReceiverParams(state->receiver, rows, state->context, false, NULL, NULL);
    count = PortalRunFetch(cursor, FETCH_FORWARD, max_rows, state->receiver);
    SPI_finish();
    return count == (uint64)max_rows;
}

static void sql_close(PgDataProxyBackendScan *scan)
{
    SqlBackendScan *state = scan->state;
    Portal cursor;

    if (state == NULL) {
        return;
    }
    if (SPI_connect() != SPI_OK_CONNECT) {
        backend_spi_failed(__func__);
    }
    cursor = state->portal == NULL ? NULL : SPI_cursor_find(state->portal);
    if (cursor != NULL) {
        SPI_cursor_close(cursor);
    }
    SPI_finish();
    if (state->receiver != NULL) {
        state->receiver->rDestroy(state->receiver);
    }
    scan->state = NULL;
}

static const PgDataProxyBackendApi sql_api = {PG_DATA_PROXY_BACKEND_ABI_VERSION, sizeof(PgDataProxyBackendApi),
                                              sql_open, sql_fetch, sql_close};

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

/** Group authorized sources before invoking a backend. Copy requests before nested SPI replaces its result table. */
static List *table_requests(Oid table)
{
    MemoryContext caller = CurrentMemoryContext;
    Oid type = REGCLASSOID;
    Datum argument = ObjectIdGetDatum(table);
    List *requests = NIL;
    const char *query = "SELECT backend, request || jsonb_build_object('request_id', gen_random_uuid()) "
                        "FROM data_proxy.backend_requests($1)";

    if (SPI_execute_with_args(query, 1, &type, &argument, NULL, true, 0) != SPI_OK_SELECT) {
        backend_spi_failed(__func__);
    }
    MemoryContextSwitchTo(caller);
    for (uint64 index = 0; index < SPI_processed; index++) {
        bool isnull;
        const Datum value = SPI_getbinval(SPI_tuptable->vals[index], SPI_tuptable->tupdesc, 2, &isnull);
        ProxyBackendCall *call = palloc0(sizeof(*call));

        if (isnull) {
            backend_spi_failed(__func__);
        }
        call->name = SPI_getvalue(SPI_tuptable->vals[index], SPI_tuptable->tupdesc, 1);
        call->request = DatumGetJsonbPCopy(value);
        if (call->name == NULL) {
            backend_spi_failed(__func__);
        }
        requests = lappend(requests, call);
    }
    return requests;
}

struct ProxyBackendStream {
    MemoryContext context;
    MemoryContextCallback cleanup;
    TupleDesc descriptor;
    Tuplestorestate *rows;
    TupleTableSlot *copy;
    List *requests;
    List *handlers;
    int position;
    const PgDataProxyBackendApi *api;
    PgDataProxyBackendScan scan;
    ProxyBackendReport *report;
    List *reports;
    const char *phase;
    bool opened;
    bool done;
    bool busy;
};

static ProxyBackendStream *active_stream;
static ProxyBackendStream *callback_stream;
static bool stream_callbacks;

// cppcheck-suppress constParameterCallback
static void stream_reset(void *argument)
{
    if (active_stream == argument) {
        active_stream = NULL;
    }
    if (callback_stream == argument) {
        callback_stream = NULL;
    }
}

static void stream_transaction(XactEvent event, void *argument)
{
    (void)argument;
    if (event == XACT_EVENT_COMMIT || event == XACT_EVENT_ABORT || event == XACT_EVENT_PARALLEL_COMMIT ||
        event == XACT_EVENT_PARALLEL_ABORT) {
        active_stream = NULL;
        callback_stream = NULL;
    }
}

static ProxyBackendStream *stream_create(TupleDesc descriptor)
{
    MemoryContext parent = CurrentMemoryContext;
    MemoryContext context = AllocSetContextCreate(parent, "pg_data_proxy backend stream", ALLOCSET_DEFAULT_SIZES);
    MemoryContext previous = MemoryContextSwitchTo(context);
    ProxyBackendStream *stream = palloc0(sizeof(*stream));

    stream->context = context;
    stream->descriptor = descriptor;
    stream->rows = tuplestore_begin_heap(true, false, work_mem);
    stream->copy = MakeSingleTupleTableSlot(descriptor, &TTSOpsMinimalTuple);
    stream->cleanup.func = stream_reset;
    stream->cleanup.arg = stream;
    MemoryContextRegisterResetCallback(context, &stream->cleanup);
    if (!stream_callbacks) {
        RegisterXactCallback(stream_transaction, NULL);
        stream_callbacks = true;
    }
    MemoryContextSwitchTo(previous);
    return stream;
}

// cppcheck-suppress constParameterCallback
static void stream_error_context(void *argument)
{
    const ProxyBackendStream *stream = argument;
    const ProxyBackendCall *call =
        stream->position < list_length(stream->requests) ? list_nth(stream->requests, stream->position) : NULL;

    errcontext("backend %s, phase %s", call == NULL ? "core" : call->name,
               stream->phase == NULL ? "resolve" : stream->phase);
}

static void stream_owned(ProxyBackendStream *stream, void (*action)(ProxyBackendStream *stream))
{
    const ProxyOwnerContext owner = pg_data_proxy_save_context();
    MemoryContext previous = MemoryContextSwitchTo(stream->context);

    ProxyBackendStream *previous_callback = callback_stream;
    ErrorContextCallback error;

    error.callback = stream_error_context;
    error.arg = stream;
    error.previous = error_context_stack;

    callback_stream = stream;
    stream->busy = true;
    PG_TRY();
    {
        error_context_stack = &error;
        pg_data_proxy_enter_owner(&owner);
        action(stream);
    }
    PG_CATCH();
    {
        stream->busy = false;
        callback_stream = previous_callback;
        if (active_stream == stream) {
            active_stream = NULL;
        }
        MemoryContextSwitchTo(previous);
        pg_data_proxy_restore_context(&owner);
        PG_RE_THROW();
    }
    PG_END_TRY();
    stream->busy = false;
    callback_stream = previous_callback;
    MemoryContextSwitchTo(previous);
    pg_data_proxy_restore_context(&owner);
}

// cppcheck-suppress constParameterCallback
static void stream_prepare(ProxyBackendStream *stream)
{
    stream->phase = "resolve";
    if (SPI_connect() != SPI_OK_CONNECT) {
        backend_spi_failed(__func__);
    }
    MemoryContextSwitchTo(stream->context);
    foreach_ptr(const ProxyBackendCall, call, stream->requests)
    {
        const BackendHandler resolved = backend_resolve(call);
        BackendHandler *handler;

        MemoryContextSwitchTo(stream->context);
        handler = palloc(sizeof(*handler));
        *handler = resolved;
        handler->name = pstrdup(resolved.name);
        handler->library = resolved.library == NULL ? NULL : pstrdup(resolved.library);
        handler->request = DatumGetJsonbPCopy(JsonbPGetDatum(resolved.request));
        stream->handlers = lappend(stream->handlers, handler);
    }
    SPI_finish();
    MemoryContextSwitchTo(stream->context);
}

static void stream_report(ProxyBackendStream *stream, const ProxyBackendCall *call, const Jsonb *request)
{
    ProxyBackendReport *report = palloc0(sizeof(*report));

    report->name = pstrdup(call->name);
    report->request = DatumGetJsonbPCopy(JsonbPGetDatum(request));
    stream->reports = lappend(stream->reports, report);
    stream->report = report;
}

static void stream_close(ProxyBackendStream *stream)
{
    if (stream->opened) {
        stream->opened = false;
        stream->phase = "close";
        stream->api->close(&stream->scan);
    }
    if (active_stream == stream) {
        active_stream = NULL;
    }
    stream->api = NULL;
}

static void stream_fill(ProxyBackendStream *stream)
{
    const int64 before = tuplestore_tuple_count(stream->rows);
    bool more = false;

    if (stream->position >= list_length(stream->requests)) {
        stream->done = true;
        return;
    }
    if (!stream->opened) {
        const ProxyBackendCall *call = list_nth(stream->requests, stream->position);
        const BackendHandler *prepared = list_nth(stream->handlers, stream->position);
        BackendHandler handler;

        stream->phase = "resolve";
        handler = backend_handler(prepared->function);

        stream_report(stream, call, prepared->request);
        stream->api = handler.library == NULL ? &sql_api : backend_api(handler.library);
        stream->scan = (PgDataProxyBackendScan){.request = prepared->request, .descriptor = stream->descriptor};
        if (handler.library == NULL) {
            SqlBackendScan *state = palloc0(sizeof(*state));

            state->handler = handler.name;
            stream->scan.state = state;
        } else {
            active_stream = stream;
        }
        stream->opened = true;
        stream->phase = "open cursor";
        stream->api->open(&stream->scan);
    }
    if (stream->opened) {
        const int64 start = tuplestore_tuple_count(stream->rows);
        int64 fetched;

        CHECK_FOR_INTERRUPTS();
        stream->phase = "fetch";
        more = stream->api->fetch(&stream->scan, stream->rows, PG_DATA_PROXY_FETCH_ROWS);
        fetched = tuplestore_tuple_count(stream->rows) - start;
        if (fetched > PG_DATA_PROXY_FETCH_ROWS || fetched < 0 || (more && fetched == 0)) {
            backend_invalid_request("backend fetch violates the batch contract");
        }
        if (!more) {
            stream_close(stream);
        }
    }
    stream->report->rows += tuplestore_tuple_count(stream->rows) - before;
    if (!more) {
        stream->position++;
        stream->done = stream->position >= list_length(stream->requests);
    }
}

/** Contention materializes only the unread remainder, leaving the consumer's current tuple untouched. */
void pg_data_proxy_stream_drain(void)
{
    ProxyBackendStream *stream = active_stream;
    MemoryContext previous;
    Tuplestorestate *buffered;

    if (stream == NULL) {
        return;
    }
    if (stream->busy) {
        backend_invalid_request("backend callbacks cannot recursively start a proxy scan");
    }
    previous = MemoryContextSwitchTo(stream->context);
    buffered = tuplestore_begin_heap(true, false, work_mem);
    while (tuplestore_gettupleslot(stream->rows, true, true, stream->copy)) {
        tuplestore_puttupleslot(buffered, stream->copy);
        ExecClearTuple(stream->copy);
    }
    tuplestore_end(stream->rows);
    stream->rows = buffered;
    while (!stream->done) {
        stream_owned(stream, stream_fill);
    }
    tuplestore_rescan(stream->rows);
    MemoryContextSwitchTo(previous);
}

static void stream_access(ProxyBackendStream *stream, Oid table, const Jsonb *work)
{
    const ProxyOwnerContext owner = pg_data_proxy_save_context();
    MemoryContext previous = CurrentMemoryContext;

    PG_TRY();
    {
        pg_data_proxy_enter_owner(&owner);
        if (SPI_connect() != SPI_OK_CONNECT) {
            backend_spi_failed(__func__);
        }
        MemoryContextSwitchTo(stream->context);
        stream->requests = table_requests(table);
        foreach_ptr(ProxyBackendCall, call, stream->requests)
        {
            if (work != NULL) {
                call->request = DatumGetJsonbP(
                    DirectFunctionCall2(jsonb_concat, JsonbPGetDatum(call->request), JsonbPGetDatum(work)));
            }
        }
        SPI_finish();
        stream_prepare(stream);
    }
    PG_CATCH();
    {
        MemoryContextSwitchTo(previous);
        pg_data_proxy_restore_context(&owner);
        PG_RE_THROW();
    }
    PG_END_TRY();
    MemoryContextSwitchTo(previous);
    pg_data_proxy_restore_context(&owner);
}

ProxyBackendStream *pg_data_proxy_stream_begin(Oid table, TupleDesc descriptor, const Jsonb *work)
{
    ProxyBackendStream *stream;

    if (callback_stream != NULL) {
        backend_invalid_request("backend callbacks cannot recursively start a proxy scan");
    }
    pg_data_proxy_stream_drain();
    stream = stream_create(descriptor);
    stream_access(stream, table, work);
    return stream;
}

bool pg_data_proxy_stream_next(ProxyBackendStream *stream, TupleTableSlot *slot)
{
    for (;;) {
        MemoryContext previous = MemoryContextSwitchTo(slot->tts_mcxt);
        const bool found = tuplestore_gettupleslot(stream->rows, true, false, slot);

        MemoryContextSwitchTo(previous);
        if (found) {
            return true;
        }
        if (stream->done) {
            return false;
        }
        if (active_stream != stream) {
            pg_data_proxy_stream_drain();
        }
        tuplestore_clear(stream->rows);
        stream_owned(stream, stream_fill);
        tuplestore_rescan(stream->rows);
    }
}

void pg_data_proxy_stream_end(ProxyBackendStream *stream)
{
    if (stream == NULL || stream->rows == NULL) {
        return;
    }
    stream_owned(stream, stream_close);
    tuplestore_end(stream->rows);
    stream->rows = NULL;
    ExecDropSingleTupleTableSlot(stream->copy);
    stream->copy = NULL;
}

List *pg_data_proxy_stream_reports(const ProxyBackendStream *stream)
{
    return stream == NULL ? NIL : stream->reports;
}

static void stream_materialize(ProxyBackendStream *stream, Tuplestorestate *rows)
{
    TupleTableSlot *slot = MakeSingleTupleTableSlot(stream->descriptor, &TTSOpsMinimalTuple);

    while (pg_data_proxy_stream_next(stream, slot)) {
        tuplestore_puttupleslot(rows, slot);
        ExecClearTuple(slot);
    }
    ExecDropSingleTupleTableSlot(slot);
    pg_data_proxy_stream_end(stream);
}

/** Extension RPCs retain their materialized output contract and share the FDW stream implementation. */
List *pg_data_proxy_table_scan(Oid table, TupleDesc descriptor, Tuplestorestate *rows, const Jsonb *work)
{
    ProxyBackendStream *stream = pg_data_proxy_stream_begin(table, descriptor, work);

    stream_materialize(stream, rows);
    return stream->reports;
}

static void backend_scan(const ProxyBackendCall *call)
{
    ProxyBackendStream *stream;
    ProxyBackendCall *copy;
    MemoryContext previous;

    if (!backend_request(call->request)) {
        return;
    }
    if (callback_stream != NULL) {
        backend_invalid_request("backend callbacks cannot recursively start a proxy scan");
    }
    pg_data_proxy_stream_drain();
    stream = stream_create(call->descriptor);
    previous = MemoryContextSwitchTo(stream->context);
    copy = palloc(sizeof(*copy));
    *copy = *call;
    copy->name = pstrdup(call->name);
    copy->request = DatumGetJsonbPCopy(JsonbPGetDatum(call->request));
    stream->requests = list_make1(copy);
    MemoryContextSwitchTo(previous);
    stream_owned(stream, stream_prepare);
    stream_materialize(stream, call->rows);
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
    backend_scan(&call);
    PG_RETURN_NULL();
}
