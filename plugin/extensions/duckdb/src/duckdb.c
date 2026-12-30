#include "postgres.h"
#include "pg_data_proxy_duckdb.h"
#include "catalog/pg_collation_d.h"
#include "access/xact.h"
#include "catalog/pg_type_d.h"
#include "executor/spi.h"
#include "tcop/dest.h"
#include "tcop/pquery.h"
#include "fmgr.h"
#include "funcapi.h"
#include "lib/stringinfo.h"
#include "miscadmin.h"
#include "parser/parse_coerce.h"
#include "utils/lsyscache.h"
#include "utils/builtins.h"
#include "utils/numeric.h"
#include "utils/timestamp.h"
#include "utils/fmgrprotos.h"
#include "utils/guc.h"
#include "utils/memutils.h"
#include "utils/portal.h"

PG_MODULE_MAGIC_EXT(.name = "pg_data_proxy_duckdb", .version = "1.0.0");
PG_FUNCTION_INFO_V1(pg_data_proxy_duckdb_handler);

/** Load only the documented core services API, never a private orchestration symbol. */
const PgDataProxyCoreApi *duckdb_core(void)
{
    union {
        void *symbol;
        PgDataProxyCoreEntrypoint core;
    } entry;
    const PgDataProxyCoreApi *api;

    entry.symbol = load_external_function("$libdir/pg_data_proxy", "pg_data_proxy_core", true, NULL);
    api = entry.core();
    if (api == NULL || api->abi_version != PG_DATA_PROXY_CORE_ABI_VERSION ||
        api->struct_size != sizeof(PgDataProxyCoreApi) || api->scan == NULL || api->column_type == NULL ||
        api->bound_text == NULL || api->rpc_relation == NULL || api->rpc_predicates == NULL) {
        ereport(ERROR, (errcode(ERRCODE_FEATURE_NOT_SUPPORTED), errmsg("incompatible core services API")));
    }
    return api;
}

/** Forced translation cannot recursively execute this backend's owner-controlled SPI scans. */
static void reject_forced_execution(void)
{
    const char *forced = GetConfigOption("duckdb.force_execution", true, false);
    bool enabled;

    if (forced != NULL && parse_bool(forced, &enabled) && enabled) {
        ereport(ERROR, (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                        errmsg("duckdb.force_execution is not supported on pg_data_proxy foreign tables"),
                        errhint("Set duckdb.force_execution to off.")));
    }
}

/** Preserve internal SPI failures as errors, never an empty backend result. */
static pg_noreturn void backend_spi_failed(const char *phase)
{
    elog(ERROR, "DuckDB backend SPI operation failed during %s", phase);
}

/** Refuse malformed protocol data before rendering SQL. */
static pg_noreturn void backend_invalid_request(const char *message)
{
    ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE), errmsg("%s", message)));
}

/** PostgreSQL owns the result descriptor and input conversions. */
static pg_noreturn void backend_wrong_shape(const char *message)
{
    ereport(ERROR, (errcode(ERRCODE_DATATYPE_MISMATCH), errmsg("%s", message)));
}

/** An unavailable source or loader fails the entire query. */
static pg_noreturn void backend_unavailable(const char *name)
{
    ereport(ERROR, (errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE), errmsg("backend %s is unavailable", name)));
}

/** Keep the same named-connection error for composition and execution. */
pg_noreturn void pg_data_proxy_unknown_connection(const char *name)
{
    ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE), errmsg("unknown DuckDB source connection: %s", name)));
}

/** The loader digest identifies configuration, not authentication. Keep each connection and project distinct. */
const char *pg_data_proxy_bigquery_catalog(const char *name, const char *reference, const char *loader)
{
    const char *revision;

    if (!DatumGetBool(
            DirectFunctionCall2Coll(textregexeq, C_COLLATION_OID, CStringGetTextDatum(reference),
                                    CStringGetTextDatum("^[A-Za-z0-9_-]+\\.[A-Za-z0-9_]+\\.[A-Za-z0-9_$-]+$")))) {
        backend_invalid_request("BigQuery reference must use project.dataset.table format");
    }
    revision = TextDatumGetCString(DirectFunctionCall1(md5_text, CStringGetTextDatum(loader)));
    return psprintf("bq:%s:%.*s:%s", name, (int)strcspn(reference, "."), reference, revision);
}

/** Explicit secrets prevent scope matching from merging two identities for the same project. */
static void backend_attach_bigquery(const char *name, const char *reference, const char *loader)
{
    const char *catalog = pg_data_proxy_bigquery_catalog(name, reference, loader);
    const char *identity = psprintf("data_proxy_source_%s", name);
    const char *project = pnstrdup(reference, strcspn(reference, "."));
    const char *query = psprintf("SELECT EXISTS (SELECT 1 FROM duckdb_secrets() WHERE name=%s) AS present",
                                 quote_literal_cstr(identity));
    Oid type = TEXTOID;
    Datum argument;
    bool isnull;
    bool present;

    /* pg_duckdb needs a literal query to infer the result type during planning. */
    if (SPI_execute(psprintf("SELECT r['present']::boolean FROM duckdb.query(%s) r", quote_literal_cstr(query)), true,
                    1) != SPI_OK_SELECT ||
        SPI_processed != 1) {
        backend_spi_failed(__func__);
    }
    present = DatumGetBool(SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull));
    if (isnull) {
        backend_spi_failed(__func__);
    }
    argument = CStringGetTextDatum(
        psprintf("ATTACH IF NOT EXISTS %s AS %s (TYPE bigquery, %sREAD_ONLY)",
                 quote_literal_cstr(psprintf("project=%s", project)), pg_data_proxy_duckdb_identifier(catalog),
                 present ? psprintf("SECRET %s, ", pg_data_proxy_duckdb_identifier(identity)) : ""));
    if (SPI_execute_with_args("SELECT duckdb.raw_query($1)", 1, &type, &argument, NULL, true, 0) != SPI_OK_SELECT) {
        backend_unavailable("BigQuery attachment");
    }
}

/** Load only owner-installed source definitions. Resolve the whole list before executing any loader. */
static bool backend_load_sources(const Jsonb *request)
{
    Oid type = JSONBOID;
    Datum argument = JsonbPGetDatum(request);
    const char *loader;
    const char *missing;
    const char *ducklake;
    const char *bigquery;
    Jsonb *connections = NULL;
    bool attach;
    Oid text_type = TEXTOID;
    Datum statement;

    if (SPI_execute_with_args("SELECT min(e.value ->> 'name') FILTER (WHERE s.name IS NULL), "
                              "coalesce(bool_or(s.type = 'ducklake'),false)::text, "
                              "string_agg(s.load, E'\\n;\\n' ORDER BY e.ordinality), "
                              "jsonb_agg(e.value || jsonb_build_object('load', s.load)) "
                              "FILTER (WHERE s.type = 'bigquery')::text "
                              "FROM jsonb_array_elements($1 -> 'sources') WITH ORDINALITY e(value, ordinality) "
                              "LEFT JOIN backends.duckdb__sources s ON s.name = e.value ->> 'name'",
                              1, &type, &argument, NULL, true, 1) != SPI_OK_SELECT ||
        SPI_processed != 1) {
        backend_spi_failed(__func__);
    }
    missing = SPI_getvalue(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1);
    ducklake = SPI_getvalue(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 2);
    loader = SPI_getvalue(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 3);
    bigquery = SPI_getvalue(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 4);

    if (missing != NULL) {
        pg_data_proxy_unknown_connection(missing);
    }
    if (ducklake == NULL || loader == NULL) {
        backend_unavailable("duckdb source");
    }
    if (bigquery != NULL) {
        connections = DatumGetJsonbP(DirectFunctionCall1(jsonb_in, CStringGetDatum(bigquery)));
    }
    attach = strcmp(ducklake, "true") == 0;

    if (loader[0] != '\0') {
        statement = CStringGetTextDatum(loader);
        if (SPI_execute_with_args("SELECT duckdb.raw_query($1)", 1, &text_type, &statement, NULL, true, 0) !=
            SPI_OK_SELECT) {
            backend_unavailable("duckdb source loader");
        }
    }

    if (connections != NULL) {
        for (uint32 index = 0; index < JB_ROOT_COUNT(connections); index++) {
            const JsonbValue *entry = getIthJsonbValueFromContainer(&connections->root, index);
            JsonbValue name;
            JsonbValue reference;
            JsonbValue definition;

            if (entry == NULL || entry->type != jbvBinary ||
                getKeyJsonValueFromContainer(entry->val.binary.data, "name", (int)strlen("name"), &name) == NULL ||
                name.type != jbvString ||
                getKeyJsonValueFromContainer(entry->val.binary.data, "reference", (int)strlen("reference"),
                                             &reference) == NULL ||
                reference.type != jbvString ||
                getKeyJsonValueFromContainer(entry->val.binary.data, "load", (int)strlen("load"), &definition) ==
                    NULL ||
                definition.type != jbvString) {
                backend_invalid_request("BigQuery source requires a connection name and table reference");
            }
            backend_attach_bigquery(pnstrdup(name.val.string.val, (size_t)name.val.string.len),
                                    pnstrdup(reference.val.string.val, (size_t)reference.val.string.len),
                                    pnstrdup(definition.val.string.val, (size_t)definition.val.string.len));
        }
    }
    return attach;
}

/** The core supplies the published path. The scan never resolves core metadata or accepts caller SQL. */
static void backend_attach(Jsonb *request, const char **phase)
{
    JsonbValue table;
    JsonbValue settings;
    JsonbValue path;
    JsonbValue schema;
    Oid type = TEXTOID;
    Datum statement;
    const char *catalog;

    if (!backend_load_sources(request)) {
        return;
    }
    *phase = "attach";
    if (getKeyJsonValueFromContainer(&request->root, "table", (int)strlen("table"), &table) == NULL ||
        table.type != jbvBinary || !JsonContainerIsObject(table.val.binary.data) ||
        getKeyJsonValueFromContainer(table.val.binary.data, "settings", (int)strlen("settings"), &settings) == NULL ||
        settings.type != jbvBinary || !JsonContainerIsObject(settings.val.binary.data) ||
        getKeyJsonValueFromContainer(settings.val.binary.data, "data_path", (int)strlen("data_path"), &path) == NULL ||
        path.type != jbvString || path.val.string.len == 0) {
        ereport(ERROR, (errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
                        errmsg("DuckLake table has no published data_path")));
    }
    if (getKeyJsonValueFromContainer(table.val.binary.data, "schema", (int)strlen("schema"), &schema) == NULL ||
        schema.type != jbvString || schema.val.string.len == 0) {
        backend_invalid_request("DuckLake table requires a schema");
    }
    catalog = pg_data_proxy_duckdb_identifier(pg_data_proxy_ducklake_catalog(JsonbValueToJsonb(&table)));
    statement = CStringGetTextDatum(
        psprintf("ATTACH IF NOT EXISTS %s AS %s (DATA_PATH %s, METADATA_SCHEMA %s, READ_ONLY)",
                 quote_literal_cstr("ducklake:ducklake_catalog"), catalog,
                 quote_literal_cstr(pnstrdup(path.val.string.val, (size_t)path.val.string.len)),
                 quote_literal_cstr(pnstrdup(schema.val.string.val, (size_t)schema.val.string.len))));
    if (SPI_execute_with_args("SELECT duckdb.raw_query($1)", 1, &type, &statement, NULL, true, 0) != SPI_OK_SELECT) {
        backend_unavailable("DuckLake attachment");
    }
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

/** DuckDB emits exact sum/count carriers for AVG; PostgreSQL owns numeric division and its result scale. */
static bool backend_average(Jsonb *request, const char *name)
{
    JsonbValue aggregate;
    JsonbValue measures;

    if (getKeyJsonValueFromContainer(&request->root, "aggregate", (int)strlen("aggregate"), &aggregate) == NULL) {
        return false;
    }

    if (aggregate.type != jbvBinary || !JsonContainerIsObject(aggregate.val.binary.data) ||
        getKeyJsonValueFromContainer(aggregate.val.binary.data, "measures", (int)strlen("measures"), &measures) ==
            NULL ||
        measures.type != jbvBinary || !JsonContainerIsArray(measures.val.binary.data)) {
        backend_invalid_request("invalid aggregate measures");
    }

    for (uint32 index = 0; index < JsonContainerSize(measures.val.binary.data); index++) {
        const JsonbValue *measure = getIthJsonbValueFromContainer(measures.val.binary.data, index);
        JsonbValue function;
        JsonbValue output;

        if (measure->type != jbvBinary || !JsonContainerIsObject(measure->val.binary.data) ||
            getKeyJsonValueFromContainer(measure->val.binary.data, "function", (int)strlen("function"), &function) ==
                NULL ||
            getKeyJsonValueFromContainer(measure->val.binary.data, "output", (int)strlen("output"), &output) == NULL ||
            function.type != jbvString || output.type != jbvString) {
            backend_invalid_request("invalid aggregate measure");
        }

        if (function.val.string.len == (int)strlen("avg") &&
            memcmp(function.val.string.val, "avg", strlen("avg")) == 0 && output.val.string.len == (int)strlen(name) &&
            memcmp(output.val.string.val, name, strlen(name)) == 0) {
            return true;
        }
    }
    return false;
}

typedef struct BackendColumn {
    int attribute;
    bool native;
    bool average;
    bool truncate;
    FmgrInfo coercion;
    PGFunction scale;
} BackendColumn;

static bool backend_native_type(Oid type)
{
    static const Oid types[] = {INT8OID,      INT4OID,        INT2OID,     BOOLOID,   UUIDOID,   DATEOID,
                                TIMESTAMPOID, TIMESTAMPTZOID, TEXTOID,     FLOAT8OID, FLOAT4OID, NUMERICOID,
                                TIMEOID,      TIMETZOID,      INTERVALOID, BYTEAOID};

    for (size_t index = 0; index < lengthof(types); index++) {
        if (types[index] == type) {
            return true;
        }
    }
    return false;
}

static bool backend_native_column(const FormData_pg_attribute *column)
{
    const Oid element = get_element_type(column->atttypid);

    return backend_native_type(column->atttypid) ||
           (column->atttypmod < 0 && OidIsValid(element) && backend_native_type(element));
}

static PGFunction backend_scale(Oid type)
{
    switch (type) {
    case NUMERICOID:
        return numeric;
    case TIMESTAMPOID:
        return timestamp_scale;
    case TIMESTAMPTZOID:
        return timestamptz_scale;
    case TIMEOID:
        return time_scale;
    case TIMETZOID:
        return timetz_scale;
    case INTERVALOID:
        return interval_scale;
    default:
        return NULL;
    }
}

static bool backend_integer(Oid type)
{
    return type == INT2OID || type == INT4OID || type == INT8OID;
}

static bool backend_coercion(Oid source, const FormData_pg_attribute *target, BackendColumn *column)
{
    Oid function;
    const bool integer = backend_integer(source);
    const bool truncate = source == NUMERICOID && backend_integer(target->atttypid);
    const bool permitted = truncate ||
                           (integer && (backend_integer(target->atttypid) || target->atttypid == NUMERICOID)) ||
                           (source == FLOAT4OID && target->atttypid == FLOAT8OID);

    column->coercion.fn_oid = InvalidOid;
    column->truncate = truncate;
    if (source == target->atttypid) {
        return true;
    }
    if (!permitted ||
        find_coercion_pathway(target->atttypid, source, COERCION_EXPLICIT, &function) != COERCION_PATH_FUNC ||
        !OidIsValid(function) || get_func_nargs(function) != 1) {
        return false;
    }
    fmgr_info(function, &column->coercion);
    return true;
}

static bool backend_row_shape(const PgDataProxyBackendScan *call, BackendColumn *columns, TupleDesc actual)
{
    const int count = call->descriptor->natts;
    const BackendColumn *last;
    bool fallback = false;

    if (count == 0) {
        backend_wrong_shape("backend result requires at least one column");
    }
    last = &columns[count - 1];

    if (actual->natts != last->attribute + (last->average ? 1 : 0)) {
        backend_wrong_shape("duckdb returned the wrong number of columns");
    }
    for (int index = 0; index < count; index++) {
        BackendColumn *column = &columns[index];
        const Oid source = TupleDescAttr(actual, column->attribute - 1)->atttypid;
        const FormData_pg_attribute *target = TupleDescAttr(call->descriptor, index);

        if (column->average) {
            if (source != NUMERICOID || TupleDescAttr(actual, column->attribute)->atttypid != INT8OID) {
                backend_wrong_shape("duckdb returned the wrong average carriers");
            }
        } else if (column->native) {
            if (!backend_coercion(source, target, column)) {
                column->native = false;
                fallback = true;
            }
        } else if (source != TEXTOID) {
            backend_wrong_shape("duckdb returned the wrong text carrier");
        }
    }
    return fallback;
}

static Datum backend_row_value(const Datum *source_values, const bool *source_nulls, BackendColumn *column,
                               const FormData_pg_attribute *target, AttInMetadata *input, int position, bool *isnull)
{
    const Datum value = source_values[column->attribute - 1];

    *isnull = source_nulls[column->attribute - 1];

    if (*isnull) {
        return (Datum)0;
    }
    if (column->average) {
        const bool count_null = source_nulls[column->attribute];
        const Datum count = source_values[column->attribute];

        if (count_null || DatumGetInt64(count) <= 0) {
            backend_wrong_shape("invalid average count");
        }
        return DirectFunctionCall2(numeric_div, value, DirectFunctionCall1(int8_numeric, count));
    }
    if (column->native) {
        Datum converted = value;

        if (column->truncate) {
            converted = DirectFunctionCall2(numeric_trunc, converted, Int32GetDatum(0));
        }
        if (OidIsValid(column->coercion.fn_oid)) {
            converted = FunctionCall1(&column->coercion, converted);
        }
        if (column->scale != NULL && target->atttypmod >= 0) {
            converted = DirectFunctionCall2(column->scale, converted, Int32GetDatum(target->atttypmod));
        }
        return converted;
    }
    return InputFunctionCall(&input->attinfuncs[position], TextDatumGetCString(value), input->attioparams[position],
                             input->atttypmods[position]);
}

typedef struct DuckdbReceiver {
    DestReceiver receiver;
    const PgDataProxyBackendScan *call;
    Tuplestorestate *rows;
} DuckdbReceiver;

typedef struct DuckdbScan {
    const char *portal;
    BackendColumn *columns;
    AttInMetadata *input;
    Datum *values;
    bool *nulls;
    DuckdbReceiver receiver;
    MemoryContext row_context;
} DuckdbScan;

static void receiver_start(DestReceiver *self, int operation, TupleDesc descriptor)
{
    (void)self;
    (void)operation;
    (void)descriptor;
}
static void receiver_end(DestReceiver *self)
{
    (void)self;
}
static bool receiver_row(TupleTableSlot *slot, DestReceiver *destination)
{
    DuckdbReceiver *receiver = (DuckdbReceiver *)destination;
    DuckdbScan *state = receiver->call->state;
    MemoryContext previous;
    slot_getallattrs(slot);
    previous = MemoryContextSwitchTo(state->row_context);
    CHECK_FOR_INTERRUPTS();
    for (int i = 0; i < receiver->call->descriptor->natts; i++) {
        state->values[i] =
            backend_row_value(slot->tts_values, slot->tts_isnull, &state->columns[i],
                              TupleDescAttr(receiver->call->descriptor, i), state->input, i, &state->nulls[i]);
    }
    tuplestore_putvalues(receiver->rows, receiver->call->descriptor, state->values, state->nulls);
    MemoryContextSwitchTo(previous);
    MemoryContextReset(state->row_context);
    return true;
}
static bool backend_rows(const PgDataProxyBackendScan *call, Tuplestorestate *rows, int max_rows)
{
    DuckdbScan *state = call->state;
    Portal cursor = SPI_cursor_find(state->portal);
    uint64 count;

    if (cursor == NULL) {
        ereport(ERROR, (errcode(ERRCODE_INVALID_CURSOR_NAME),
                        errmsg("the proxy stream's backend cursor is no longer available"),
                        errhint("Close and reopen the proxy cursor.")));
    }
    state->receiver.rows = rows;
    count = PortalRunFetch(cursor, FETCH_FORWARD, (long)max_rows, &state->receiver.receiver);
    return count == (uint64)max_rows;
}

static void backend_projection(StringInfo sql, Jsonb *request, const FormData_pg_attribute *column, int index,
                               BackendColumn *transport)
{
    const char *name = NameStr(column->attname);

    if (transport->average) {
        appendStringInfo(sql, "%sr[%s] AS %s, r[%s]::bigint AS %s", index == 0 ? "" : ", ",
                         quote_literal_cstr(psprintf("%s_sum", name)), quote_identifier(name),
                         quote_literal_cstr(psprintf("%s_count", name)), quote_identifier(psprintf("%s_count", name)));
    } else {
        const char *source = backend_column_type(request, index);
        appendStringInfo(sql, "%sr[%s]%s%s AS %s", index == 0 ? "" : ", ", quote_literal_cstr(name),
                         transport->native ? "" : backend_column_cast(source, column->atttypid),
                         transport->native && column->atttypid != TEXTOID ? "" : "::text", quote_identifier(name));
    }
}

static void backend_query(StringInfo sql, const PgDataProxyBackendScan *call, Jsonb *request, const char *composed,
                          BackendColumn *columns)
{
    int attribute = 1;

    resetStringInfo(sql);
    appendStringInfoString(sql, "SELECT ");
    for (int index = 0; index < call->descriptor->natts; index++) {
        const FormData_pg_attribute *column = TupleDescAttr(call->descriptor, index);

        if (column->attisdropped) {
            backend_wrong_shape("backend result descriptor contains a dropped column");
        }
        columns[index].attribute = attribute;
        backend_projection(sql, request, column, index, &columns[index]);
        attribute += columns[index].average ? 2 : 1;
    }
    /* pg_duckdb infers its row type from a literal query at plan time, not a bound parameter. */
    appendStringInfo(sql, " FROM duckdb.query(%s) r", quote_literal_cstr(composed));
}

static void backend_setup(void)
{
    if (SPI_execute("SELECT duckdb.raw_query('SET allocator_background_threads=true; SET "
                    "allocator_flush_threshold=''16MiB''; LOAD httpfs; LOAD postgres_scanner; LOAD ducklake')",
                    true, 0) != SPI_OK_SELECT) {
        backend_spi_failed("setup");
    }
}

/** Native-safe values bypass text. PostgreSQL owns fallback input, type modifiers and AVG division. */
static Portal backend_duckdb(const PgDataProxyBackendScan *call, Jsonb *request, BackendColumn *columns,
                             const char **phase)
{
    MemoryContext caller = CurrentMemoryContext;
    const char *composed = pg_data_proxy_compose_request(request);
    StringInfoData sql;
    Portal cursor;

    initStringInfo(&sql);
    for (int index = 0; index < call->descriptor->natts; index++) {
        const FormData_pg_attribute *column = TupleDescAttr(call->descriptor, index);

        columns[index].native = backend_native_column(column);
        columns[index].average = backend_average(request, NameStr(column->attname));
        columns[index].scale = backend_scale(column->atttypid);
    }
    backend_query(&sql, call, request, composed, columns);
    *phase = "setup";
    backend_setup();
    *phase = "load source";
    backend_attach(request, phase);
    *phase = "load extension";
    if (SPI_execute_with_args(
            "SELECT duckdb.raw_query('LOAD datasketches FROM query.farm') "
            "WHERE jsonb_path_exists($1, '$.aggregate.measures[*] ? (@.function == \"approx_count_distinct\")')",
            1, &(Oid){JSONBOID}, &(Datum){JsonbPGetDatum(request)}, NULL, true, 0) != SPI_OK_SELECT) {
        backend_unavailable("DuckDB datasketches");
    }
    *phase = "open cursor";
    cursor = SPI_cursor_open_with_args(NULL, sql.data, 0, NULL, NULL, NULL, true, 0);
    if (cursor == NULL || cursor->tupDesc == NULL) {
        backend_unavailable("duckdb");
    }
    cursor->visible = false;
    MemoryContextSwitchTo(caller);
    if (backend_row_shape(call, columns, cursor->tupDesc)) {
        SPI_cursor_close(cursor);
        backend_query(&sql, call, request, composed, columns);
        cursor = SPI_cursor_open_with_args(NULL, sql.data, 0, NULL, NULL, NULL, true, 0);
        MemoryContextSwitchTo(caller);
        if (cursor == NULL || cursor->tupDesc == NULL || backend_row_shape(call, columns, cursor->tupDesc)) {
            backend_wrong_shape("source types changed while preparing text carriers");
        }
        cursor->visible = false;
    }
    return cursor;
}

/** Named SPI portals outlive SPI_finish. Their transaction resource owner handles error cleanup. */
// cppcheck-suppress constParameterCallback
static void duckdb_error_context(void *argument)
{
    const char *const *phase = (const char *const *)argument;

    errcontext("backend duckdb, phase %s", *phase);
}

static void duckdb_open(PgDataProxyBackendScan *scan)
{
    MemoryContext caller = CurrentMemoryContext;
    DuckdbScan *state;
    Portal cursor;

    const char *phase = "open cursor";
    ErrorContextCallback error;

    error.callback = duckdb_error_context;
    error.arg = (void *)&phase;
    error.previous = error_context_stack;
    error_context_stack = &error;
    reject_forced_execution();
    if (IsSubTransaction()) {
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED), errmsg("DuckDB proxy scans cannot start in a subtransaction"),
                 errhint("Start the scan outside SAVEPOINT and PL/pgSQL EXCEPTION blocks.")));
    }
    if (SPI_connect() != SPI_OK_CONNECT) {
        backend_spi_failed(__func__);
    }
    MemoryContextSwitchTo(caller);
    state = palloc0(sizeof(*state));
    scan->state = state;
    state->columns = palloc0_array(BackendColumn, (Size)scan->descriptor->natts);
    state->input = TupleDescGetAttInMetadata(scan->descriptor);
    state->values = palloc_array(Datum, (Size)scan->descriptor->natts);
    state->nulls = palloc_array(bool, (Size)scan->descriptor->natts);
    state->row_context = AllocSetContextCreate(caller, "pg_data_proxy conversion", ALLOCSET_SMALL_SIZES);
    cursor = backend_duckdb(scan, scan->request, state->columns, &phase);
    MemoryContextSwitchTo(caller);
    state->portal = pstrdup(cursor->name);
    state->receiver = (DuckdbReceiver){.receiver = {.receiveSlot = receiver_row,
                                                    .rStartup = receiver_start,
                                                    .rShutdown = receiver_end,
                                                    .rDestroy = receiver_end,
                                                    .mydest = DestTuplestore},
                                       .call = scan};
    SPI_finish();
    error_context_stack = error.previous;
}

static bool duckdb_fetch(const PgDataProxyBackendScan *scan, Tuplestorestate *rows, int max_rows)
{
    bool more;

    if (SPI_connect() != SPI_OK_CONNECT) {
        backend_spi_failed(__func__);
    }
    more = backend_rows(scan, rows, max_rows);
    SPI_finish();
    return more;
}

static void duckdb_close(PgDataProxyBackendScan *scan)
{
    DuckdbScan *state = scan->state;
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
    MemoryContextDelete(state->row_context);
    scan->state = NULL;
}

/** Every backend, including DuckDB, consumes the same public ABI. */
const PgDataProxyBackendApi *pg_data_proxy_backend(void)
{
    static const PgDataProxyBackendApi api = {PG_DATA_PROXY_BACKEND_ABI_VERSION, (uint32)sizeof(PgDataProxyBackendApi),
                                              duckdb_open, duckdb_fetch, duckdb_close};

    reject_forced_execution();
    return &api;
}

/** The registry requires a catalog function to identify this library. Scans use the pg_data_proxy_backend ABI. */
Datum pg_data_proxy_duckdb_handler(PG_FUNCTION_ARGS)
{
    (void)fcinfo;
    ereport(ERROR, (errcode(ERRCODE_FEATURE_NOT_SUPPORTED), errmsg("use pg_data_proxy backend dispatch")));
    PG_RETURN_NULL();
}
