#include "postgres.h"
#include "pg_data_proxy_backend.h"
#include "catalog/pg_type_d.h"
#include "executor/spi.h"
#include "funcapi.h"
#include "fmgr.h"
#include "miscadmin.h"
#include "utils/builtins.h"
#include "utils/guc.h"
#include "utils/memutils.h"

PG_MODULE_MAGIC;
PG_FUNCTION_INFO_V1(pg_data_proxy_test_handler);
PG_FUNCTION_INFO_V1(pg_data_proxy_test_mode);
PG_FUNCTION_INFO_V1(pg_data_proxy_test_core_api);

typedef enum TestMode {
    TEST_NORMAL,
    TEST_BAD_VERSION,
    TEST_BAD_SIZE,
    TEST_NO_CALLBACK,
    TEST_NULL_API,
    TEST_CANCEL,
    TEST_ERROR
} TestMode;

static TestMode mode = TEST_NORMAL;

/** Use the test's native PostgreSQL reference function as the library's data source. */
static void test_scan(const PgDataProxyBackendScan *scan)
{
    Oid type = JSONBOID;
    Datum value = JsonbPGetDatum(scan->request);
    const char *query = "SELECT id, label FROM plugin_test.library_reference($1)";

    if (mode == TEST_CANCEL) {
        query = "SELECT id, label FROM plugin_test.library_reference($1), pg_sleep(60)";
    }
    if (mode == TEST_ERROR) {
        ereport(ERROR, (errcode(ERRCODE_FDW_ERROR), errmsg("test library failure")));
    }
    if (SPI_connect() != SPI_OK_CONNECT ||
        SPI_execute_with_args(query, 1, &type, &value, NULL, true, 0) != SPI_OK_SELECT) {
        elog(ERROR, "test library SPI operation failed");
    }
    for (uint64 index = 0; index < SPI_processed; index++) {
        tuplestore_puttuple(scan->rows, SPI_tuptable->vals[index]);
    }
    SPI_finish();
}

/** Returning a fixed API makes loader validation observable without another library artifact. */
const PgDataProxyBackendApi *pg_data_proxy_backend(void)
{
    static const PgDataProxyBackendApi api = {PG_DATA_PROXY_BACKEND_ABI_VERSION, (uint32)sizeof(PgDataProxyBackendApi),
                                              test_scan};
    static const PgDataProxyBackendApi bad_version = {PG_DATA_PROXY_BACKEND_ABI_VERSION + 1,
                                                      (uint32)sizeof(PgDataProxyBackendApi), test_scan};
    static const PgDataProxyBackendApi bad_size = {PG_DATA_PROXY_BACKEND_ABI_VERSION, 0, test_scan};
    static const PgDataProxyBackendApi no_callback = {PG_DATA_PROXY_BACKEND_ABI_VERSION,
                                                      (uint32)sizeof(PgDataProxyBackendApi), NULL};

    if (mode == TEST_BAD_VERSION) {
        return &bad_version;
    }
    if (mode == TEST_BAD_SIZE) {
        return &bad_size;
    }
    if (mode == TEST_NO_CALLBACK) {
        return &no_callback;
    }
    return mode == TEST_NULL_API ? NULL : &api;
}

/** PostgreSQL validates this SQL symbol at CREATE FUNCTION. The core must use pg_data_proxy_backend instead. */
Datum pg_data_proxy_test_handler(PG_FUNCTION_ARGS)
{
    (void)fcinfo;
    ereport(ERROR, (errcode(ERRCODE_FEATURE_NOT_SUPPORTED), errmsg("test library SQL shim must not execute")));
    PG_RETURN_NULL();
}

/** Select a deliberately invalid API or result for the next test call in this backend process. */
Datum pg_data_proxy_test_mode(PG_FUNCTION_ARGS)
{
    const char *name = text_to_cstring(PG_GETARG_TEXT_PP(0));
    static const struct {
        const char *name;
        TestMode mode;
    } modes[] = {{"normal", TEST_NORMAL},        {"version", TEST_BAD_VERSION}, {"size", TEST_BAD_SIZE},
                 {"callback", TEST_NO_CALLBACK}, {"null_api", TEST_NULL_API},   {"error", TEST_ERROR},
                 {"cancel", TEST_CANCEL}};

    for (size_t index = 0; index < sizeof(modes) / sizeof(modes[0]); index++) {
        if (strcmp(name, modes[index].name) == 0) {
            mode = modes[index].mode;
            PG_RETURN_VOID();
        }
    }
    ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE), errmsg("unknown test library mode")));
    PG_RETURN_VOID();
}

/** Exercise every core service through the public entry point, not private linked symbols. */
Datum pg_data_proxy_test_core_api(PG_FUNCTION_ARGS)
{
    union {
        void *symbol;
        PgDataProxyCoreEntrypoint core;
    } entry;
    const PgDataProxyCoreApi *api;
    ReturnSetInfo *result = castNode(ReturnSetInfo, fcinfo->resultinfo);
    const Oid table = PG_GETARG_OID(0);
    const char *type;
    const char *bound;

    entry.symbol = load_external_function("$libdir/pg_data_proxy", "pg_data_proxy_core", true, NULL);
    api = entry.core();
    if (api == NULL || api->abi_version != (uint32)PG_GETARG_INT32(2) ||
        api->struct_size != sizeof(PgDataProxyCoreApi)) {
        ereport(ERROR, (errcode(ERRCODE_FEATURE_NOT_SUPPORTED), errmsg("incompatible core services API")));
    }
    type = api->column_type(table, 1);
    bound = api->bound_text(INT8OID, Int64GetDatum(PG_INT64_MAX));
    if (type == NULL || strcmp(type, "bigint") != 0 || strcmp(bound, "9223372036854775807") != 0) {
        ereport(ERROR, (errmsg("core type or bound service returned the wrong value")));
    }
    InitMaterializedSRF(fcinfo, MAT_SRF_USE_EXPECTED_DESC);
    (void)api->scan(table, result->setDesc, result->setResult, PG_ARGISNULL(1) ? NULL : PG_GETARG_JSONB_P(1));
    PG_RETURN_NULL();
}
