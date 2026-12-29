#include "postgres.h"
#include "pg_data_proxy_duckdb.h"
#include "catalog/pg_collation_d.h"
#include "catalog/pg_type_d.h"
#include "executor/spi.h"
#include "fmgr.h"
#include "funcapi.h"
#include "lib/stringinfo.h"
#include "miscadmin.h"
#include "utils/builtins.h"
#include "utils/fmgrprotos.h"
#include "utils/guc.h"
#include "utils/memutils.h"
#include "utils/portal.h"

PG_MODULE_MAGIC_EXT(.name = "pg_data_proxy_duckdb", .version = "1.0.0");
PG_FUNCTION_INFO_V1(pg_data_proxy_duckdb_handler);

enum { DUCKDB_FETCH_ROWS = 1024 };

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
        api->bound_text == NULL) {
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
static pg_noreturn void backend_spi_failed(void)
{
    elog(ERROR, "DuckDB backend SPI operation failed");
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
        backend_spi_failed();
    }
    present = DatumGetBool(SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull));
    if (isnull) {
        backend_spi_failed();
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
                              "string_agg(s.load, ';' ORDER BY e.ordinality), "
                              "jsonb_agg(e.value || jsonb_build_object('load', s.load)) "
                              "FILTER (WHERE s.type = 'bigquery')::text "
                              "FROM jsonb_array_elements($1 -> 'sources') WITH ORDINALITY e(value, ordinality) "
                              "LEFT JOIN backends.duckdb__sources s ON s.name = e.value ->> 'name'",
                              1, &type, &argument, NULL, true, 1) != SPI_OK_SELECT ||
        SPI_processed != 1) {
        backend_spi_failed();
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
static void backend_attach(const Jsonb *request)
{
    Oid type = JSONBOID;
    Datum argument = JsonbPGetDatum(request);
    const char *attach;
    Oid text_type = TEXTOID;
    Datum statement;

    if (!backend_load_sources(request)) {
        return;
    }

    if (SPI_execute_with_args(
            "SELECT format('ATTACH IF NOT EXISTS %L AS %I (DATA_PATH %L, METADATA_SCHEMA %L, READ_ONLY)', "
            "'ducklake:ducklake_catalog', 'dl_' || ($1 -> 'table' ->> 'schema'), "
            "$1 -> 'table' -> 'settings' ->> 'data_path', $1 -> 'table' ->> 'schema') "
            "WHERE jsonb_typeof($1 -> 'table' -> 'settings' -> 'data_path') = 'string' "
            "AND $1 -> 'table' -> 'settings' ->> 'data_path' <> ''",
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

/** Finalize AVG carriers in C. An SQL cast would let pg_duckdb translate numeric division to a fixed decimal. */
static char *backend_average_value(char *carrier)
{
    char *separator = carrier + strcspn(carrier, "/");
    Datum sum;
    Datum count;
    Datum average;

    if (*separator != '/') {
        backend_wrong_shape("invalid average carrier");
    }

    *separator = '\0';

    sum = DirectFunctionCall3(numeric_in, CStringGetDatum(carrier), ObjectIdGetDatum(InvalidOid), Int32GetDatum(-1));
    count = DirectFunctionCall3(numeric_in, CStringGetDatum(separator + 1), ObjectIdGetDatum(InvalidOid),
                                Int32GetDatum(-1));
    average = DirectFunctionCall2(numeric_div, sum, count);
    return DatumGetCString(DirectFunctionCall1(numeric_out, average));
}

/** NULL aggregate sums represent empty averages. Other text values pass directly to PostgreSQL input functions. */
static char *backend_row_value(HeapTuple row, int column, bool average)
{
    char *value = SPI_getvalue(row, SPI_tuptable->tupdesc, column + 1);

    return average && value != NULL ? backend_average_value(value) : value;
}

/** Apply PostgreSQL input functions and typmods outside DuckDB, with bounded conversion memory per row. */
static void backend_text_rows(const PgDataProxyBackendScan *call, Portal cursor, Jsonb *request)
{
    AttInMetadata *input = TupleDescGetAttInMetadata(call->descriptor);
    char **values = palloc0_array(char *, (Size)call->descriptor->natts);
    MemoryContext row_context =
        AllocSetContextCreate(CurrentMemoryContext, "pg_data_proxy conversion", ALLOCSET_SMALL_SIZES);

    bool *averages = palloc0_array(bool, (Size)call->descriptor->natts);

    for (int index = 0; index < call->descriptor->natts; index++) {
        averages[index] = backend_average(request, NameStr(TupleDescAttr(call->descriptor, index)->attname));
    }

    for (;;) {
        SPI_cursor_fetch(cursor, true, DUCKDB_FETCH_ROWS);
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
                values[column] = backend_row_value(SPI_tuptable->vals[index], column, averages[column]);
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

/** The DuckDB row path uses only text carriers. Division takes place in PostgreSQL, outside duckdb.query. */
static void backend_projection(StringInfo sql, Jsonb *request, const FormData_pg_attribute *column, int index)
{
    const char *name = NameStr(column->attname);

    if (backend_average(request, name)) {
        const char *sum = quote_literal_cstr(psprintf("%s_sum", name));
        const char *count = quote_literal_cstr(psprintf("%s_count", name));

        appendStringInfo(sql, "%s(r[%s]::text || '/' || r[%s]::text) AS %s", index == 0 ? "" : ", ", sum, count,
                         pg_data_proxy_duckdb_identifier(name));
    } else {
        appendStringInfo(sql, "%sr[%s]%s::text AS %s", index == 0 ? "" : ", ", quote_literal_cstr(name),
                         backend_column_cast(backend_column_type(request, index), column->atttypid),
                         pg_data_proxy_duckdb_identifier(name));
    }
}

/** DuckDB returns text. PostgreSQL, not DuckDB's SQL translator, owns casts such as jsonb and typmods. */
static void backend_duckdb(const PgDataProxyBackendScan *call, Jsonb *request)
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
        backend_projection(&sql, request, column, index);
    }
    /* pg_duckdb infers its row type from a literal query at plan time, not a bound parameter. */
    appendStringInfo(&sql, " FROM duckdb.query(%s) r", quote_literal_cstr(composed));
    if (SPI_execute("SELECT duckdb.raw_query('SET allocator_background_threads=true; "
                    "SET allocator_flush_threshold=''16MiB''')",
                    true, 0) != SPI_OK_SELECT) {
        backend_unavailable("DuckDB allocator settings");
    }
    backend_attach(request);
    if (SPI_execute_with_args(
            "SELECT duckdb.raw_query('LOAD datasketches FROM query.farm') "
            "WHERE jsonb_path_exists($1, '$.aggregate.measures[*] ? (@.function == \"approx_count_distinct\")')",
            1, &(Oid){JSONBOID}, &(Datum){JsonbPGetDatum(request)}, NULL, true, 0) != SPI_OK_SELECT) {
        backend_unavailable("DuckDB datasketches");
    }
    cursor = SPI_cursor_open_with_args(NULL, sql.data, 0, NULL, NULL, NULL, true, 0);
    if (cursor == NULL || cursor->tupDesc == NULL) {
        backend_unavailable("duckdb");
    }
    backend_text_rows(call, cursor, request);
    SPI_cursor_close(cursor);
}

/** Own the SPI lifetime. The core owns privileges, authorization, descriptor and output storage. */
static void duckdb_scan(const PgDataProxyBackendScan *scan)
{
    reject_forced_execution();
    if (SPI_connect() != SPI_OK_CONNECT) {
        backend_spi_failed();
    }
    backend_duckdb(scan, scan->request);
    SPI_finish();
}

/** Every backend, including DuckDB, consumes the same public ABI. */
const PgDataProxyBackendApi *pg_data_proxy_backend(void)
{
    static const PgDataProxyBackendApi api = {PG_DATA_PROXY_BACKEND_ABI_VERSION, (uint32)sizeof(PgDataProxyBackendApi),
                                              duckdb_scan};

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
