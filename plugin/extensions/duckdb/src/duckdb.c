#include "postgres.h"
#include "pg_data_proxy_duckdb.h"
#include "access/xact.h"
#include "catalog/pg_type_d.h"
#include "executor/spi.h"
#include "fmgr.h"
#include "tcop/pquery.h"
#include "utils/builtins.h"
#include "utils/guc.h"
#include "utils/memutils.h"
#include "utils/portal.h"

PG_MODULE_MAGIC_EXT(.name = "pg_data_proxy_duckdb", .version = "1.0.0");
PG_FUNCTION_INFO_V1(pg_data_proxy_duckdb_handler);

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

typedef struct DuckdbScan {
    const char *portal;
    DuckdbTransport *transport;
} DuckdbScan;

/** Native-safe values bypass text. PostgreSQL owns fallback input, type modifiers and AVG division. */
static Portal backend_duckdb(const PgDataProxyBackendScan *call, Jsonb *request, DuckdbTransport *transport,
                             const char **phase)
{
    MemoryContext caller = CurrentMemoryContext;
    const char *composed = duckdb_compose_request(request);
    StringInfoData sql;
    Portal cursor;

    initStringInfo(&sql);
    duckdb_transport_query(&sql, call, composed, transport);
    *phase = "setup";
    duckdb_setup();
    *phase = "load source";
    duckdb_attach(request, phase);
    *phase = "load extension";
    if (SPI_execute_with_args(
            "SELECT duckdb.raw_query('LOAD datasketches FROM query.farm') "
            "WHERE jsonb_path_exists($1, '$.aggregate.measures[*] ? (@.function == \"approx_count_distinct\")')",
            1, &(Oid){JSONBOID}, &(Datum){JsonbPGetDatum(request)}, NULL, true, 0) != SPI_OK_SELECT) {
        duckdb_unavailable("DuckDB datasketches");
    }
    *phase = "open cursor";
    cursor = SPI_cursor_open_with_args(NULL, sql.data, 0, NULL, NULL, NULL, true, 0);
    if (cursor == NULL || cursor->tupDesc == NULL) {
        duckdb_unavailable("duckdb");
    }
    cursor->visible = false;
    MemoryContextSwitchTo(caller);
    if (duckdb_transport_shape(call, transport, cursor->tupDesc)) {
        SPI_cursor_close(cursor);
        duckdb_transport_query(&sql, call, composed, transport);
        cursor = SPI_cursor_open_with_args(NULL, sql.data, 0, NULL, NULL, NULL, true, 0);
        MemoryContextSwitchTo(caller);
        if (cursor == NULL || cursor->tupDesc == NULL || duckdb_transport_shape(call, transport, cursor->tupDesc)) {
            duckdb_wrong_shape("source types changed while preparing text carriers");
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
        duckdb_spi_failed(__func__);
    }
    MemoryContextSwitchTo(caller);
    state = palloc0(sizeof(*state));
    scan->state = state;
    state->transport = duckdb_transport_create(scan);
    cursor = backend_duckdb(scan, scan->request, state->transport, &phase);
    MemoryContextSwitchTo(caller);
    state->portal = pstrdup(cursor->name);
    SPI_finish();
    error_context_stack = error.previous;
}

static bool duckdb_fetch(const PgDataProxyBackendScan *scan, Tuplestorestate *rows, int max_rows)
{
    bool more;
    DuckdbScan *state = scan->state;
    Portal cursor;

    if (SPI_connect() != SPI_OK_CONNECT) {
        duckdb_spi_failed(__func__);
    }
    cursor = SPI_cursor_find(state->portal);

    if (cursor == NULL) {
        ereport(ERROR, (errcode(ERRCODE_INVALID_CURSOR_NAME), errmsg("DuckDB backend cursor is unavailable")));
    }
    more = PortalRunFetch(cursor, FETCH_FORWARD, (long)max_rows, duckdb_transport_receiver(state->transport, rows)) ==
           (uint64)max_rows;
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
        duckdb_spi_failed(__func__);
    }
    cursor = state->portal == NULL ? NULL : SPI_cursor_find(state->portal);
    if (cursor != NULL) {
        SPI_cursor_close(cursor);
    }
    SPI_finish();
    duckdb_transport_close(state->transport);
    scan->state = NULL;
}

Datum pg_data_proxy_duckdb_handler(PG_FUNCTION_ARGS)
{
    static PgDataProxyBackendRoutine routine = {PG_DATA_PROXY_ABI_VERSION, (uint32)sizeof(PgDataProxyBackendRoutine),
                                                duckdb_open, duckdb_fetch, duckdb_close};

    (void)fcinfo;
    reject_forced_execution();
    PG_RETURN_POINTER(&routine);
}
