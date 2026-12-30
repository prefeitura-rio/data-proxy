#include "postgres.h"
#include "pg_data_proxy_duckdb.h"
#include "catalog/pg_collation_d.h"
#include "catalog/pg_type_d.h"
#include "executor/spi.h"
#include "fmgr.h"
#include "utils/builtins.h"
#include "utils/fmgrprotos.h"
#include "utils/memutils.h"

pg_noreturn void duckdb_spi_failed(const char *phase)
{
    elog(ERROR, "DuckDB source SPI operation failed during %s", phase);
}
pg_noreturn void duckdb_unavailable(const char *name)
{
    ereport(ERROR, (errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE), errmsg("backend %s is unavailable", name)));
}

/** Keep the same named-connection error for composition and execution. */
pg_noreturn void duckdb_unknown_connection(const char *name)
{
    ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE), errmsg("unknown DuckDB source connection: %s", name)));
}

/** The loader digest identifies configuration, not authentication. Keep each connection and project distinct. */
const char *duckdb_bigquery_catalog(const char *name, const char *reference, const char *loader)
{
    const char *revision;

    if (!DatumGetBool(
            DirectFunctionCall2Coll(textregexeq, C_COLLATION_OID, CStringGetTextDatum(reference),
                                    CStringGetTextDatum("^[A-Za-z0-9_-]+\\.[A-Za-z0-9_]+\\.[A-Za-z0-9_$-]+$")))) {
        pg_data_proxy_invalid_parameter("BigQuery reference must use project.dataset.table format");
    }
    revision = TextDatumGetCString(DirectFunctionCall1(md5_text, CStringGetTextDatum(loader)));
    return psprintf("bq:%s:%.*s:%s", name, (int)strcspn(reference, "."), reference, revision);
}

const char *duckdb_ducklake_catalog(const char *schema, const char *path)
{
    const char *identity = psprintf("%zu:%s%s", strlen(schema), schema, path);
    const char *revision = TextDatumGetCString(DirectFunctionCall1(md5_text, CStringGetTextDatum(identity)));

    return psprintf("dl_%s_%s", schema, revision);
}

/** Explicit secrets prevent scope matching from merging two identities for the same project. */
static void backend_attach_bigquery(const char *name, const char *reference, const char *loader)
{
    const char *catalog = duckdb_bigquery_catalog(name, reference, loader);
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
        duckdb_spi_failed(__func__);
    }
    present = DatumGetBool(SPI_getbinval(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1, &isnull));
    if (isnull) {
        duckdb_spi_failed(__func__);
    }
    argument =
        CStringGetTextDatum(psprintf("ATTACH IF NOT EXISTS %s AS %s (TYPE bigquery, %sREAD_ONLY)",
                                     quote_literal_cstr(psprintf("project=%s", project)), duckdb_identifier(catalog),
                                     present ? psprintf("SECRET %s, ", duckdb_identifier(identity)) : ""));
    if (SPI_execute_with_args("SELECT duckdb.raw_query($1)", 1, &type, &argument, NULL, true, 0) != SPI_OK_SELECT) {
        duckdb_unavailable("BigQuery attachment");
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
        duckdb_spi_failed(__func__);
    }
    missing = SPI_getvalue(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1);
    ducklake = SPI_getvalue(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 2);
    loader = SPI_getvalue(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 3);
    bigquery = SPI_getvalue(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 4);

    if (missing != NULL) {
        duckdb_unknown_connection(missing);
    }
    if (ducklake == NULL || loader == NULL) {
        duckdb_unavailable("duckdb source");
    }
    if (bigquery != NULL) {
        connections = DatumGetJsonbP(DirectFunctionCall1(jsonb_in, CStringGetDatum(bigquery)));
    }
    attach = strcmp(ducklake, "true") == 0;

    if (loader[0] != '\0') {
        statement = CStringGetTextDatum(loader);
        if (SPI_execute_with_args("SELECT duckdb.raw_query($1)", 1, &text_type, &statement, NULL, true, 0) !=
            SPI_OK_SELECT) {
            duckdb_unavailable("duckdb source loader");
        }
    }

    if (connections != NULL) {
        for (uint32 index = 0; index < JB_ROOT_COUNT(connections); index++) {
            const JsonbValue *entry = getIthJsonbValueFromContainer(&connections->root, index);
            JsonbValue name;
            JsonbValue reference;
            JsonbValue definition;

            if (entry == NULL || entry->type != jbvBinary ||
                pg_data_proxy_json_get(entry->val.binary.data, "name", &name) == NULL || name.type != jbvString ||
                pg_data_proxy_json_get(entry->val.binary.data, "reference", &reference) == NULL ||
                reference.type != jbvString ||
                pg_data_proxy_json_get(entry->val.binary.data, "load", &definition) == NULL ||
                definition.type != jbvString) {
                pg_data_proxy_invalid_parameter("BigQuery source requires a connection name and table reference");
            }
            backend_attach_bigquery(pnstrdup(name.val.string.val, (size_t)name.val.string.len),
                                    pnstrdup(reference.val.string.val, (size_t)reference.val.string.len),
                                    pnstrdup(definition.val.string.val, (size_t)definition.val.string.len));
        }
    }
    return attach;
}

static const char *attach_catalog(const char *schema, const char *path);

/** The core supplies the published path. The scan never resolves core metadata or accepts caller SQL. */
void duckdb_attach(Jsonb *request, const char **phase)
{
    JsonbValue table;
    JsonbValue settings;
    JsonbValue path;
    JsonbValue schema;

    if (!backend_load_sources(request)) {
        return;
    }
    *phase = "attach";
    if (pg_data_proxy_json_get(&request->root, "table", &table) == NULL || table.type != jbvBinary ||
        !JsonContainerIsObject(table.val.binary.data) ||
        pg_data_proxy_json_get(table.val.binary.data, "settings", &settings) == NULL || settings.type != jbvBinary ||
        !JsonContainerIsObject(settings.val.binary.data) ||
        pg_data_proxy_json_get(settings.val.binary.data, "data_path", &path) == NULL || path.type != jbvString ||
        path.val.string.len == 0) {
        ereport(ERROR, (errcode(ERRCODE_OBJECT_NOT_IN_PREREQUISITE_STATE),
                        errmsg("DuckLake table has no published data_path")));
    }
    if (pg_data_proxy_json_get(table.val.binary.data, "schema", &schema) == NULL || schema.type != jbvString ||
        schema.val.string.len == 0) {
        pg_data_proxy_invalid_parameter("DuckLake table requires a schema");
    }
    (void)attach_catalog(pnstrdup(schema.val.string.val, (size_t)schema.val.string.len),
                         pnstrdup(path.val.string.val, (size_t)path.val.string.len));
}

void duckdb_setup(void)
{
    if (SPI_execute("SELECT duckdb.raw_query('SET allocator_background_threads=true; SET "
                    "allocator_flush_threshold=''16MiB''; LOAD httpfs; LOAD postgres_scanner; LOAD ducklake')",
                    true, 0) != SPI_OK_SELECT) {
        duckdb_spi_failed("setup");
    }
}

static const char *attach_catalog(const char *schema, const char *path)
{
    const char *catalog = duckdb_ducklake_catalog(schema, path);
    Datum statement;
    Oid type = TEXTOID;

    statement =
        CStringGetTextDatum(psprintf("ATTACH IF NOT EXISTS %s AS %s (DATA_PATH %s, METADATA_SCHEMA %s, READ_ONLY)",
                                     quote_literal_cstr("ducklake:ducklake_catalog"), duckdb_identifier(catalog),
                                     quote_literal_cstr(path), quote_literal_cstr(schema)));
    if (SPI_execute_with_args("SELECT duckdb.raw_query($1)", 1, &type, &statement, NULL, true, 0) != SPI_OK_SELECT) {
        duckdb_unavailable("DuckLake attachment");
    }
    return catalog;
}

PG_FUNCTION_INFO_V1(pg_data_proxy_duckdb_attach);
Datum pg_data_proxy_duckdb_attach(PG_FUNCTION_ARGS)
{
    MemoryContext caller = CurrentMemoryContext;
    const char *catalog;
    const text *result;

    if (SPI_connect() != SPI_OK_CONNECT) {
        duckdb_spi_failed(__func__);
    }
    duckdb_setup();
    catalog = attach_catalog(text_to_cstring(PG_GETARG_TEXT_PP(0)), text_to_cstring(PG_GETARG_TEXT_PP(1)));
    MemoryContextSwitchTo(caller);
    result = cstring_to_text(catalog);
    SPI_finish();
    PG_RETURN_TEXT_P(result);
}

PG_FUNCTION_INFO_V1(pg_data_proxy_duckdb_setup);
Datum pg_data_proxy_duckdb_setup(PG_FUNCTION_ARGS)
{
    (void)fcinfo;
    if (SPI_connect() != SPI_OK_CONNECT) {
        duckdb_spi_failed(__func__);
    }
    duckdb_setup();
    SPI_finish();
    PG_RETURN_VOID();
}
