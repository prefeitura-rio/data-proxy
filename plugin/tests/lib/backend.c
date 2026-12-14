#include "postgres.h"
#include "pg_data_proxy_backend.h"
#include "catalog/pg_type_d.h"
#include "executor/spi.h"
#include "fmgr.h"
#include "miscadmin.h"
#include "utils/builtins.h"
#include "utils/guc.h"
#include "utils/memutils.h"

PG_MODULE_MAGIC;
PG_FUNCTION_INFO_V1(pg_data_proxy_test_handler);
PG_FUNCTION_INFO_V1(pg_data_proxy_test_mode);

typedef enum TestMode {
    TEST_NORMAL,
    TEST_BAD_VERSION,
    TEST_BAD_SIZE,
    TEST_NO_CALLBACK,
    TEST_NULL_API,
    TEST_NULL_RESULT,
    TEST_NO_ROWS,
    TEST_WRONG_NAME,
    TEST_WRONG_TYPE,
    TEST_WRONG_COUNT,
    TEST_ERROR
} TestMode;

static TestMode mode = TEST_NORMAL;

/** Use the test's native PostgreSQL reference function as the library's data source. */
static ProxyBackendResult test_scan(Jsonb *request)
{
    ProxyBackendResult result = {.descriptor = NULL, .rows = NULL};
    const MemoryContext caller_context = CurrentMemoryContext;
    MemoryContext spi_context;
    Oid type = JSONBOID;
    Datum value = JsonbPGetDatum(request);
    const char *query = "SELECT id, label FROM plugin_test.library_reference($1)";

    if (mode == TEST_NULL_RESULT) {
        return result;
    }
    if (mode == TEST_ERROR) {
        ereport(ERROR, (errcode(ERRCODE_FDW_ERROR), errmsg("test library failure")));
    }
    if (mode == TEST_WRONG_NAME) {
        query = "SELECT id AS other_id, label FROM plugin_test.library_reference($1) WHERE false";
    } else if (mode == TEST_WRONG_TYPE) {
        query = "SELECT id::text, label FROM plugin_test.library_reference($1) WHERE false";
    } else if (mode == TEST_WRONG_COUNT) {
        query = "SELECT id FROM plugin_test.library_reference($1) WHERE false";
    }
    if (SPI_connect() != SPI_OK_CONNECT ||
        SPI_execute_with_args(query, 1, &type, &value, NULL, true, 0) != SPI_OK_SELECT) {
        elog(ERROR, "test library SPI operation failed");
    }
    spi_context = MemoryContextSwitchTo(caller_context);
    result.descriptor = CreateTupleDescCopy(SPI_tuptable->tupdesc);
    result.rows = tuplestore_begin_heap(true, false, work_mem);
    for (uint64 index = 0; index < SPI_processed; index++) {
        tuplestore_puttuple(result.rows, SPI_tuptable->vals[index]);
    }
    if (mode == TEST_NO_ROWS) {
        tuplestore_end(result.rows);
        result.rows = NULL;
    }
    MemoryContextSwitchTo(spi_context);
    SPI_finish();
    return result;
}

/** Returning a fixed API makes loader validation observable without another library artifact. */
const ProxyBackendApi *data_proxy_backend(void)
{
    static const ProxyBackendApi api = {PROXY_BACKEND_ABI_VERSION, (uint32)sizeof(ProxyBackendApi), test_scan};
    static const ProxyBackendApi bad_version = {PROXY_BACKEND_ABI_VERSION + 1, (uint32)sizeof(ProxyBackendApi),
                                                test_scan};
    static const ProxyBackendApi bad_size = {PROXY_BACKEND_ABI_VERSION, 0, test_scan};
    static const ProxyBackendApi no_callback = {PROXY_BACKEND_ABI_VERSION, (uint32)sizeof(ProxyBackendApi), NULL};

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

/** PostgreSQL validates this SQL symbol at CREATE FUNCTION. The core must use data_proxy_backend instead. */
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
                 {"callback", TEST_NO_CALLBACK}, {"null_api", TEST_NULL_API},   {"null_result", TEST_NULL_RESULT},
                 {"no_rows", TEST_NO_ROWS},      {"name", TEST_WRONG_NAME},     {"type", TEST_WRONG_TYPE},
                 {"count", TEST_WRONG_COUNT},    {"error", TEST_ERROR}};

    for (size_t index = 0; index < sizeof(modes) / sizeof(modes[0]); index++) {
        if (strcmp(name, modes[index].name) == 0) {
            mode = modes[index].mode;
            PG_RETURN_VOID();
        }
    }
    ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE), errmsg("unknown test library mode")));
    PG_RETURN_VOID();
}
