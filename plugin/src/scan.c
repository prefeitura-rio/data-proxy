#include "postgres.h"
#include "pg_data_proxy.h"
#include "executor/executor.h"
#include "miscadmin.h"
#include "utils/guc.h"
#include "utils/memutils.h"
#include "utils/rel.h"

/** Query-owned rows and iteration state for one foreign scan. */
typedef struct ProxyScan {
    Tuplestorestate *rows;
    TupleTableSlot *buffer;
    bool loaded;
} ProxyScan;

/** Allocate execution state without resolving claims or invoking a backend during EXPLAIN. */
void pg_data_proxy_begin_scan(ForeignScanState *node, int flags)
{
    ProxyScan *state;
    (void)flags;

    state = MemoryContextAllocZero(node->ss.ps.state->es_query_cxt, sizeof(*state));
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
static void scan_rows(Oid table, TupleDesc descriptor, Tuplestorestate *output)
{
    TupleDesc live = live_descriptor(descriptor);
    Tuplestorestate *rows;
    TupleTableSlot *slot;

    if (live == NULL) {
        pg_data_proxy_table_scan(table, descriptor, output);
        return;
    }
    rows = tuplestore_begin_heap(true, false, work_mem);
    slot = MakeSingleTupleTableSlot(live, &TTSOpsMinimalTuple);
    pg_data_proxy_table_scan(table, live, rows);
    tuplestore_rescan(rows);
    copy_live_rows(descriptor, output, slot, rows);
    ExecDropSingleTupleTableSlot(slot);
    tuplestore_end(rows);
    FreeTupleDesc(live);
}

/** Resolve access and fill the query-owned store before returning any row. */
static void load_scan(ForeignScanState *node)
{
    ProxyScan *state = node->fdw_state;
    const Oid table = RelationGetRelid(node->ss.ss_currentRelation);
    MemoryContext previous = MemoryContextSwitchTo(node->ss.ps.state->es_query_cxt);

    state->rows = tuplestore_begin_heap(true, false, work_mem);
    scan_rows(table, node->ss.ss_ScanTupleSlot->tts_tupleDescriptor, state->rows);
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
    state->rows = NULL;
    state->loaded = false;
}

/** Release scan resources after successful or early termination. */
void pg_data_proxy_end_scan(ForeignScanState *node)
{
    ProxyScan *state = node->fdw_state;

    if (state != NULL) {
        pg_data_proxy_rescan(node);
        ExecDropSingleTupleTableSlot(state->buffer);
    }
}
