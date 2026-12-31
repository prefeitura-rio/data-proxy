#include "postgres.h"
#include "pg_data_proxy.h"
#include "access/htup_details.h"
#include "access/table.h"
#include "access/tableam.h"
#include "catalog/namespace.h"
#include "catalog/pg_extension.h"
#include "catalog/pg_language_d.h"
#include "catalog/pg_proc.h"
#include "catalog/pg_type_d.h"
#include "commands/extension.h"
#include "commands/trigger.h"
#include "executor/executor.h"
#include "executor/spi.h"
#include "fmgr.h"
#include "miscadmin.h"
#include "nodes/makefuncs.h"
#include "utils/builtins.h"
#include "utils/guc.h"
#include "utils/inval.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"
#include "utils/rel.h"
#include "utils/snapmgr.h"
#include "utils/syscache.h"

PG_FUNCTION_INFO_V1(pg_data_proxy_invalidate_backends);

/** Preserve an internal SPI failure instead of silently retaining stale plans. */
pg_noreturn void pg_data_proxy_spi_failed(const char *phase)
{
    elog(ERROR, "pg_data_proxy backend SPI operation failed during %s", phase);
}

/** Invalidate cached foreign-table plans through PostgreSQL relcache messages. */
static void invalidate_foreign_tables(void)
{
    const int attribute = 1;

    if (SPI_connect() != SPI_OK_CONNECT) {
        pg_data_proxy_spi_failed(__func__);
    }

    if (SPI_execute("SELECT t.ftrelid FROM pg_foreign_table t "
                    "JOIN pg_foreign_server s ON s.oid = t.ftserver "
                    "JOIN pg_foreign_data_wrapper w ON w.oid = s.srvfdw WHERE w.fdwname = 'pg_data_proxy'",
                    true, 0) != SPI_OK_SELECT) {
        pg_data_proxy_spi_failed(__func__);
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
Oid pg_data_proxy_owner(void)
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

/** Run trusted backend work with restricted name resolution and restore caller state on every exit. */
void pg_data_proxy_as_owner(void (*action)(void *), void *argument)
{
    Oid user;
    int security;
    const int guc_level = NewGUCNestLevel();
    MemoryContext previous = CurrentMemoryContext;

    GetUserIdAndSecContext(&user, &security);
    PG_TRY();
    {
        SetUserIdAndSecContext(pg_data_proxy_owner(), security | SECURITY_LOCAL_USERID_CHANGE);
        set_config_option("search_path", "pg_catalog, pg_temp", PGC_USERSET, PGC_S_SESSION, GUC_ACTION_SAVE, true, 0,
                          false);
        action(argument);
    }
    PG_FINALLY();
    {
        SetUserIdAndSecContext(user, security);
        AtEOXact_GUC(false, guc_level);
        MemoryContextSwitchTo(previous);
    }
    PG_END_TRY();
}

/** Fail closed for a disabled backend, a dropped handler or an invalid registry entry. */
pg_noreturn void pg_data_proxy_backend_unavailable(const char *name)
{
    ereport(ERROR, (errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE), errmsg("backend %s is unavailable", name)));
}

/** Read a required field from the fixed registry query. */
static Datum backend_field(int column)
{
    bool isnull;
    const Datum value = SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, column, &isnull);

    if (isnull) {
        pg_data_proxy_backend_unavailable("registry entry");
    }
    return value;
}

/** Recheck the callable contract, because ALTER FUNCTION can change an already registered handler. */
ProxyBackendHandler pg_data_proxy_backend_handler(Oid function)
{
    HeapTuple tuple = SearchSysCache1(PROCOID, ObjectIdGetDatum(function));
    Form_pg_proc handler;
    ProxyBackendHandler resolved = {.function = function, .name = NULL, .routine = NULL};

    if (!HeapTupleIsValid(tuple)) {
        pg_data_proxy_backend_unavailable("registered handler");
    }

    handler = (Form_pg_proc)GETSTRUCT(tuple);

    if (strcmp(get_namespace_name(handler->pronamespace), "backends") != 0 ||
        handler->proowner != pg_data_proxy_owner() || handler->prokind != PROKIND_FUNCTION ||
        handler->provolatile != PROVOLATILE_STABLE || handler->pronargs != 1 ||
        (handler->prolang == ClanguageId
             ? handler->proargtypes.values[0] != INTERNALOID || handler->proretset || handler->prorettype != INTERNALOID
             : handler->proargtypes.values[0] != JSONBOID || !handler->proretset || handler->prorettype != RECORDOID)) {
        ReleaseSysCache(tuple);
        pg_data_proxy_backend_unavailable("registered handler");
    }

    resolved.name = quote_qualified_identifier(get_namespace_name(handler->pronamespace), NameStr(handler->proname));

    if (handler->prolang == ClanguageId) {
        const void *routine = DatumGetPointer(OidFunctionCall1(function, PointerGetDatum(NULL)));

        resolved.routine = routine;
        if (resolved.routine == NULL || resolved.routine->abi_version != PG_DATA_PROXY_ABI_VERSION ||
            resolved.routine->struct_size != sizeof(PgDataProxyBackendRoutine) || resolved.routine->open == NULL ||
            resolved.routine->fetch == NULL || resolved.routine->close == NULL) {
            ereport(ERROR, (errcode(ERRCODE_FEATURE_NOT_SUPPORTED), errmsg("incompatible backend routine")));
        }
    }

    ReleaseSysCache(tuple);
    return resolved;
}

/** Catalog inspection uses table access, not SQL planning, and may inspect a library API without scanning its source.
 */
static Jsonb *backend_capabilities(const char *name)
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
                pg_data_proxy_backend_unavailable(name);
            }
            result = DatumGetJsonbPCopy(value);
            value = slot_getattr(slot, handler_attribute, &isnull);
            if (!isnull) {
                (void)pg_data_proxy_backend_handler(DatumGetObjectId(value));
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

typedef struct ProxyCapabilityRead {
    Oid table;
    List *result;
} ProxyCapabilityRead;

// cppcheck-suppress constParameterCallback
static void read_capabilities(void *argument)
{
    ProxyCapabilityRead *read = argument;

    foreach_ptr(const char, entry, pg_data_proxy_backend_names(read->table))
    {
        read->result = lappend(read->result, backend_capabilities(entry));
    }
}

List *pg_data_proxy_capabilities(Oid table)
{
    ProxyCapabilityRead read = {.table = table};

    pg_data_proxy_as_owner(read_capabilities, &read);
    return read.result;
}

static JsonbContainer *backend_container(JsonbContainer *object, const char *name)
{
    JsonbValue value;

    if (object == NULL) {
        return NULL;
    }
    if (!JsonContainerIsObject(object)) {
        pg_data_proxy_invalid_parameter("backend work must be an object");
    }
    if (pg_data_proxy_json_get(object, name, &value) == NULL) {
        return NULL;
    }
    if (value.type != jbvBinary) {
        pg_data_proxy_invalid_parameter("backend work member must be a container");
    }
    return value.val.binary.data;
}

static const char *backend_string(JsonbContainer *object, const char *name)
{
    const char *value;

    if (!JsonContainerIsObject(object)) {
        pg_data_proxy_invalid_parameter("backend work member must be an object");
    }
    value = pg_data_proxy_json_text(object, name);
    if (value == NULL) {
        pg_data_proxy_invalid_parameter("backend work member must be a string");
    }
    return value;
}

static bool backend_predicates_capable(const List *capabilities, JsonbContainer *predicates)
{
    check_stack_depth();
    if (predicates == NULL) {
        return true;
    }
    if (!JsonContainerIsArray(predicates)) {
        pg_data_proxy_invalid_parameter("backend predicates must be an array");
    }
    for (uint32 index = 0; index < JsonContainerSize(predicates); index++) {
        const JsonbValue *entry = getIthJsonbValueFromContainer(predicates, index);
        JsonbContainer *predicate;
        const char *operation;

        if (entry->type != jbvBinary) {
            pg_data_proxy_invalid_parameter("backend predicate must be an object");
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
        for (uint32 index = 0; index < JsonContainerSize(array); index++) {
            const JsonbValue *entry = getIthJsonbValueFromContainer(array, index);
            JsonbContainer *item;

            item = entry->val.binary.data;
            if (!pg_data_proxy_capable(capabilities, category == 0 ? "order" : "aggregates",
                                       category == 0 ? backend_string(item, "type") : NULL,
                                       category == 0 ? "C" : backend_string(item, "function"))) {
                return false;
            }
        }
    }
    return pg_data_proxy_json_get(&request->root, "limit", &limit) == NULL ||
           pg_data_proxy_capable(capabilities, "limit", NULL, NULL);
}

/** Resolve a live registry row before any selected backend starts execution. */
ProxyBackendHandler pg_data_proxy_backend_resolve(const char *name, Jsonb *request)
{
    enum { REGISTRY_HANDLER = 1, REGISTRY_ENABLED, REGISTRY_CAPABILITIES };
    Oid arguments[] = {TEXTOID};
    Datum values[] = {CStringGetTextDatum(name)};
    int status;

    status = SPI_execute_with_args("SELECT handler::oid, enabled, capabilities "
                                   "FROM data_proxy.backends WHERE name = $1",
                                   1, arguments, values, NULL, true, 1);
    if (status != SPI_OK_SELECT || SPI_processed != 1) {
        pg_data_proxy_backend_unavailable(name);
    }
    if (!DatumGetBool(backend_field(REGISTRY_ENABLED))) {
        pg_data_proxy_backend_unavailable(name);
    }
    if (!backend_work_capable(list_make1(DatumGetJsonbP(backend_field(REGISTRY_CAPABILITIES))), request)) {
        ereport(ERROR, (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                        errmsg("backend %s does not declare the requested work", name)));
    }
    return pg_data_proxy_backend_handler(DatumGetObjectId(backend_field(REGISTRY_HANDLER)));
}
