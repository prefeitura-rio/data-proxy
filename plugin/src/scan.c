#include "postgres.h"
#include "pg_data_proxy.h"
#include "executor/executor.h"
#include "commands/explain_format.h"
#include "commands/explain_state.h"
#include "utils/builtins.h"
#include "utils/acl.h"
#include "miscadmin.h"
#include "utils/guc.h"
#include "utils/memutils.h"
#include "utils/rel.h"

/** Query-owned rows and iteration state for one foreign scan. */
typedef struct ProxyScan {
    Tuplestorestate *rows;
    TupleTableSlot *buffer;
    bool loaded;
    List *reports;
    MemoryContext context;
} ProxyScan;

/** Allocate execution state without resolving claims or invoking a backend during EXPLAIN. */
void pg_data_proxy_begin_scan(ForeignScanState *node, int flags)
{
    ProxyScan *state;
    (void)flags;

    if (node->ss.ss_currentRelation != NULL) {
        (void)pg_data_proxy_capabilities(RelationGetRelid(node->ss.ss_currentRelation));
    } else {
        const ForeignScan *scan = castNode(ForeignScan, node->ss.ps.plan);
        const Oid table = DatumGetObjectId(castNode(Const, list_nth(scan->fdw_private, PROXY_AGG_TABLE))->constvalue);

        (void)pg_data_proxy_capabilities(table);
    }
    state = MemoryContextAllocZero(node->ss.ps.state->es_query_cxt, sizeof(*state));
    state->context =
        AllocSetContextCreate(node->ss.ps.state->es_query_cxt, "pg_data_proxy scan", ALLOCSET_DEFAULT_SIZES);
    state->buffer = MakeSingleTupleTableSlot(node->ss.ss_ScanTupleSlot->tts_tupleDescriptor, &TTSOpsMinimalTuple);
    node->fdw_state = state;
}

/** Backend descriptors contain only live columns, while PostgreSQL retains dropped attribute positions. */
static TupleDesc live_descriptor(TupleDesc table)
{
    int count = 0;
    TupleDesc live;

    for (int index = 0; index < table->natts; index++) {
        if (!TupleDescAttr(table, index)->attisdropped) {
            count++;
        }
    }
    if (count == table->natts) {
        return NULL;
    }
    live = CreateTemplateTupleDesc(count);
    count = 0;
    for (int index = 0; index < table->natts; index++) {
        if (!TupleDescAttr(table, index)->attisdropped) {
            count++;
            TupleDescCopyEntry(live, (AttrNumber)count, table, (AttrNumber)(index + 1));
        }
    }
    return live;
}

/** Restore dropped positions as NULL without converting the backend's validated native values to text. */
static void copy_live_rows(TupleDesc table, Tuplestorestate *output, TupleTableSlot *input, Tuplestorestate *rows)
{
    Datum *values = palloc0_array(Datum, (Size)table->natts);
    bool *nulls = palloc_array(bool, (Size)table->natts);

    while (tuplestore_gettupleslot(rows, true, false, input)) {
        int position = 0;

        CHECK_FOR_INTERRUPTS();
        for (int index = 0; index < table->natts; index++) {
            nulls[index] = true;
            if (!TupleDescAttr(table, index)->attisdropped) {
                position++;
                values[index] = slot_getattr(input, position, &nulls[index]);
            }
        }
        tuplestore_putvalues(output, table, values, nulls);
        ExecClearTuple(input);
    }
    pfree(values);
    pfree(nulls);
}

/** Keep the common path direct. Only a manually altered table needs a live-column row store. */
static List *scan_rows(Oid table, TupleDesc descriptor, Tuplestorestate *output, const Jsonb *work)
{
    TupleDesc live = live_descriptor(descriptor);
    Tuplestorestate *rows;
    TupleTableSlot *slot;
    List *reports;

    if (live == NULL) {
        return pg_data_proxy_table_scan(table, descriptor, output, work);
    }
    rows = tuplestore_begin_heap(true, false, work_mem);
    slot = MakeSingleTupleTableSlot(live, &TTSOpsMinimalTuple);
    reports = pg_data_proxy_table_scan(table, live, rows, work);
    tuplestore_rescan(rows);
    copy_live_rows(descriptor, output, slot, rows);
    ExecDropSingleTupleTableSlot(slot);
    tuplestore_end(rows);
    FreeTupleDesc(live);
    return reports;
}

/** Denied ungrouped aggregates still produce COUNT zero and NULL for every other measure, without a backend call. */
static void empty_aggregate(const ForeignScanState *node, ProxyScan *state)
{
    const ForeignScan *scan = castNode(ForeignScan, node->ss.ps.plan);
    const List *metadata = scan->fdw_private;
    TupleDesc descriptor = node->ss.ss_ScanTupleSlot->tts_tupleDescriptor;
    Datum *values;
    bool *nulls;
    const List *empty;
    int index = 0;

    if (state->reports != NIL || list_length(metadata) <= PROXY_AGG_EMPTY) {
        return;
    }
    empty = list_nth(metadata, PROXY_AGG_EMPTY);
    if (empty == NIL) {
        return;
    }
    values = palloc0_array(Datum, (Size)descriptor->natts);
    nulls = palloc_array(bool, (Size)descriptor->natts);
    foreach_int(count, empty)
    {
        values[index] = Int64GetDatum(0);
        nulls[index++] = count == 0;
    }
    tuplestore_putvalues(state->rows, descriptor, values, nulls);
    pfree(values);
    pfree(nulls);
}

/** Resolve access and fill the query-owned store before returning any row. */
static void load_scan(ForeignScanState *node)
{
    ProxyScan *state = node->fdw_state;
    const ForeignScan *scan = castNode(ForeignScan, node->ss.ps.plan);
    const Oid table = node->ss.ss_currentRelation == NULL
                          ? DatumGetObjectId(castNode(Const, list_nth(scan->fdw_private, PROXY_AGG_TABLE))->constvalue)
                          : RelationGetRelid(node->ss.ss_currentRelation);
    MemoryContext previous = MemoryContextSwitchTo(state->context);

    state->rows = tuplestore_begin_heap(true, false, work_mem);
    state->reports =
        scan_rows(table, node->ss.ss_ScanTupleSlot->tts_tupleDescriptor, state->rows, pg_data_proxy_bind(node));
    empty_aggregate(node, state);
    tuplestore_rescan(state->rows);
    state->loaded = true;
    MemoryContextSwitchTo(previous);
}

/** Return one row, retaining spilled tuples in the query memory context. */
TupleTableSlot *pg_data_proxy_iterate_scan(ForeignScanState *node)
{
    ProxyScan *state = node->fdw_state;
    TupleTableSlot *slot = node->ss.ss_ScanTupleSlot;
    MemoryContext previous;

    if (!state->loaded) {
        load_scan(node);
    }
    ExecClearTuple(slot);
    previous = MemoryContextSwitchTo(node->ss.ps.state->es_query_cxt);
    if (tuplestore_gettupleslot(state->rows, true, false, state->buffer)) {
        ExecCopySlot(slot, state->buffer);
    }
    MemoryContextSwitchTo(previous);
    return slot;
}

/** Discard cached rows so rescans reapply the current execution context. */
void pg_data_proxy_rescan(ForeignScanState *node)
{
    ProxyScan *state = node->fdw_state;

    ExecClearTuple(state->buffer);
    if (state->rows != NULL) {
        tuplestore_end(state->rows);
    }
    MemoryContextReset(state->context);
    state->rows = NULL;
    state->loaded = false;
    state->reports = NIL;
}

/** Ordinary EXPLAIN never loads the scan. Request text requires both the GUC and current superuser privileges. */
void pg_data_proxy_explain_backends(const ForeignScanState *node, struct ExplainState *explain)
{
    const ProxyScan *state = node->fdw_state;
    bool requests = false;
    const char *setting = GetConfigOption("pg_data_proxy.explain_requests", false, false);

    if (!explain->analyze || state == NULL) {
        return;
    }
    (void)parse_bool(setting, &requests);
    foreach_ptr(const ProxyBackendReport, report, state->reports)
    {
        ExplainPropertyInteger(psprintf("pg_data_proxy backend %s rows", report->name), NULL, report->rows, explain);
        if (requests && superuser()) {
            ExplainPropertyText(psprintf("pg_data_proxy backend %s request", report->name),
                                JsonbToCString(NULL, &report->request->root, (int)VARSIZE(report->request)), explain);
        }
    }
}

/** Release scan resources after successful or early termination. */
void pg_data_proxy_end_scan(ForeignScanState *node)
{
    ProxyScan *state = node->fdw_state;

    if (state != NULL) {
        pg_data_proxy_rescan(node);
        ExecDropSingleTupleTableSlot(state->buffer);
        MemoryContextDelete(state->context);
    }
}
