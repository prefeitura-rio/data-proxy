#include "postgres.h"
#include "pg_data_proxy.h"
#include "access/xact.h"
#include "catalog/pg_type_d.h"
#include "executor/executor.h"
#include "executor/spi.h"
#include "executor/tstoreReceiver.h"
#include "fmgr.h"
#include "lib/stringinfo.h"
#include "miscadmin.h"
#include "tcop/pquery.h"
#include "utils/builtins.h"
#include "utils/fmgrprotos.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"
#include "utils/portal.h"

typedef struct ProxyBackendCall {
    Oid function;
    const char *name;
    Jsonb *request;
} ProxyBackendCall;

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

typedef struct ProxySqlBackendScan {
    const char *handler;
    const char *portal;
    MemoryContext context;
    DestReceiver *receiver;
} ProxySqlBackendScan;

static void sql_open(PgDataProxyBackendScan *scan)
{
    ProxySqlBackendScan *state = scan->state;
    MemoryContext context = CurrentMemoryContext;
    Portal cursor;

    if (SPI_connect() != SPI_OK_CONNECT) {
        pg_data_proxy_spi_failed(__func__);
    }
    cursor = SPI_cursor_open_with_args(NULL, backend_query(state->handler, scan->descriptor), 1, &(Oid){JSONBOID},
                                       &(Datum){JsonbPGetDatum(scan->request)}, NULL, true, 0);
    if (cursor == NULL) {
        pg_data_proxy_backend_unavailable(state->handler);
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
    ProxySqlBackendScan *state = scan->state;
    Portal cursor;
    uint64 count;

    if (SPI_connect() != SPI_OK_CONNECT) {
        pg_data_proxy_spi_failed(__func__);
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
    ProxySqlBackendScan *state = scan->state;
    Portal cursor;

    if (state == NULL) {
        return;
    }
    if (SPI_connect() != SPI_OK_CONNECT) {
        pg_data_proxy_spi_failed(__func__);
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

static const PgDataProxyBackendRoutine sql_routine = {
    PG_DATA_PROXY_ABI_VERSION, (uint32)sizeof(PgDataProxyBackendRoutine), sql_open, sql_fetch, sql_close};

/** Group authorized sources before invoking a backend. Copy requests before nested SPI replaces its result table. */
static List *table_requests(Oid table)
{
    MemoryContext caller = CurrentMemoryContext;
    Oid type = REGCLASSOID;
    Datum argument = ObjectIdGetDatum(table);
    List *requests = NIL;
    const char *query = "SELECT backend, request "
                        "FROM data_proxy.requests($1)";

    if (SPI_execute_with_args(query, 1, &type, &argument, NULL, true, 0) != SPI_OK_SELECT) {
        pg_data_proxy_spi_failed(__func__);
    }
    MemoryContextSwitchTo(caller);
    for (uint64 index = 0; index < SPI_processed; index++) {
        bool isnull;
        const Datum value = SPI_getbinval(SPI_tuptable->vals[index], SPI_tuptable->tupdesc, 2, &isnull);
        ProxyBackendCall *call = palloc0(sizeof(*call));

        if (isnull) {
            pg_data_proxy_spi_failed(__func__);
        }
        call->name = SPI_getvalue(SPI_tuptable->vals[index], SPI_tuptable->tupdesc, 1);
        call->request = DatumGetJsonbPCopy(value);
        if (call->name == NULL) {
            pg_data_proxy_spi_failed(__func__);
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
    int position;
    const PgDataProxyBackendRoutine *routine;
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
        pg_data_proxy_spi_failed(__func__);
    }
    MemoryContextSwitchTo(stream->context);
    foreach_ptr(ProxyBackendCall, call, stream->requests)
    {
        const ProxyBackendHandler resolved = pg_data_proxy_backend_resolve(call->name, call->request);

        MemoryContextSwitchTo(stream->context);
        call->function = resolved.function;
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
        stream->routine->close(&stream->scan);
    }
    if (active_stream == stream) {
        active_stream = NULL;
    }
    stream->routine = NULL;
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
        ProxyBackendHandler handler;

        stream->phase = "resolve";
        handler = pg_data_proxy_backend_handler(call->function);

        stream_report(stream, call, call->request);
        stream->routine = handler.routine == NULL ? &sql_routine : handler.routine;
        stream->scan = (PgDataProxyBackendScan){.request = call->request, .descriptor = stream->descriptor};
        if (handler.routine == NULL) {
            ProxySqlBackendScan *state = palloc0(sizeof(*state));

            state->handler = handler.name;
            stream->scan.state = state;
        } else {
            active_stream = stream;
        }
        stream->opened = true;
        stream->phase = "open cursor";
        stream->routine->open(&stream->scan);
    }
    if (stream->opened) {
        const int64 start = tuplestore_tuple_count(stream->rows);
        int64 fetched;

        CHECK_FOR_INTERRUPTS();
        stream->phase = "fetch";
        more = stream->routine->fetch(&stream->scan, stream->rows, PG_DATA_PROXY_FETCH_ROWS);
        fetched = tuplestore_tuple_count(stream->rows) - start;
        if (fetched > PG_DATA_PROXY_FETCH_ROWS || fetched < 0 || (more && fetched == 0)) {
            pg_data_proxy_invalid_parameter("backend fetch violates the batch contract");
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
        pg_data_proxy_invalid_parameter("backend callbacks cannot recursively start a proxy scan");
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
            pg_data_proxy_spi_failed(__func__);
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
        pg_data_proxy_invalid_parameter("backend callbacks cannot recursively start a proxy scan");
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
