#include "postgres.h"
#include "pg_data_proxy.h"
#include "nodes/value.h"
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
    ProxyBackendStream *stream;
    TupleDesc live;
    TupleTableSlot *buffer;
    bool empty_returned;
    MemoryContext context;
} ProxyScan;

/** Validate catalog backend contracts without resolving claims or opening a source. */
static void check_backends(const ForeignScanState *node)
{
    if (node->ss.ss_currentRelation != NULL) {
        (void)pg_data_proxy_capabilities(RelationGetRelid(node->ss.ss_currentRelation));
    } else {
        const ForeignScan *scan = castNode(ForeignScan, node->ss.ps.plan);
        const Oid table = DatumGetObjectId(castNode(Const, list_nth(scan->fdw_private, PROXY_AGG_TABLE))->constvalue);

        (void)pg_data_proxy_capabilities(table);
    }
}

/** Allocate execution state without resolving claims or invoking a backend during EXPLAIN. */
void pg_data_proxy_begin_scan(ForeignScanState *node, int flags)
{
    ProxyScan *state;
    (void)flags;

    check_backends(node);
    state = MemoryContextAllocZero(node->ss.ps.state->es_query_cxt, sizeof(*state));
    state->context =
        AllocSetContextCreate(node->ss.ps.state->es_query_cxt, "pg_data_proxy scan", ALLOCSET_DEFAULT_SIZES);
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

static void copy_live_row(TupleTableSlot *output, TupleTableSlot *input)
{
    int position = 0;

    for (int index = 0; index < output->tts_tupleDescriptor->natts; index++) {
        output->tts_isnull[index] = true;
        if (!TupleDescAttr(output->tts_tupleDescriptor, index)->attisdropped) {
            position++;
            output->tts_values[index] = slot_getattr(input, position, &output->tts_isnull[index]);
        }
    }
    ExecStoreVirtualTuple(output);
    ExecMaterializeSlot(output);
}

static void load_scan(ForeignScanState *node)
{
    ProxyScan *state = node->fdw_state;
    const ForeignScan *scan = castNode(ForeignScan, node->ss.ps.plan);
    const Oid table = node->ss.ss_currentRelation == NULL
                          ? DatumGetObjectId(castNode(Const, list_nth(scan->fdw_private, PROXY_AGG_TABLE))->constvalue)
                          : RelationGetRelid(node->ss.ss_currentRelation);
    TupleDesc descriptor = node->ss.ss_ScanTupleSlot->tts_tupleDescriptor;
    MemoryContext previous = MemoryContextSwitchTo(state->context);

    pg_data_proxy_stream_drain();
    state->live = live_descriptor(descriptor);
    state->buffer = MakeSingleTupleTableSlot(state->live == NULL ? descriptor : state->live, &TTSOpsMinimalTuple);
    state->stream = pg_data_proxy_stream_begin(table, state->buffer->tts_tupleDescriptor, pg_data_proxy_bind(node));
    MemoryContextSwitchTo(previous);
}

static bool empty_aggregate(const ForeignScanState *node)
{
    ProxyScan *state = node->fdw_state;
    const ForeignScan *scan = castNode(ForeignScan, node->ss.ps.plan);
    const List *metadata = scan->fdw_private;
    TupleTableSlot *slot = node->ss.ss_ScanTupleSlot;
    const List *empty;
    int index = 0;

    if (state->empty_returned || pg_data_proxy_stream_reports(state->stream) != NIL ||
        list_length(metadata) <= PROXY_AGG_EMPTY) {
        return false;
    }
    empty = list_nth(metadata, PROXY_AGG_EMPTY);
    if (empty == NIL) {
        return false;
    }
    foreach_ptr(const Const, value, empty)
    {
        slot->tts_values[index] = value->constvalue;
        slot->tts_isnull[index++] = value->constisnull;
    }
    ExecStoreVirtualTuple(slot);
    state->empty_returned = true;
    return true;
}

TupleTableSlot *pg_data_proxy_iterate_scan(ForeignScanState *node)
{
    ProxyScan *state = node->fdw_state;
    TupleTableSlot *slot = node->ss.ss_ScanTupleSlot;
    MemoryContext previous;

    if (state->stream == NULL) {
        load_scan(node);
    }
    ExecClearTuple(slot);
    previous = MemoryContextSwitchTo(node->ss.ps.ps_ExprContext->ecxt_per_tuple_memory);
    if (pg_data_proxy_stream_next(state->stream, state->buffer)) {
        MemoryContextSwitchTo(slot->tts_mcxt);
        if (state->live == NULL) {
            ExecCopySlot(slot, state->buffer);
        } else {
            copy_live_row(slot, state->buffer);
        }
    } else {
        (void)empty_aggregate(node);
    }
    MemoryContextSwitchTo(previous);
    return slot;
}

void pg_data_proxy_rescan(ForeignScanState *node)
{
    ProxyScan *state = node->fdw_state;

    pg_data_proxy_stream_end(state->stream);
    if (state->buffer != NULL) {
        ExecDropSingleTupleTableSlot(state->buffer);
    }
    MemoryContextReset(state->context);
    state->stream = NULL;
    state->buffer = NULL;
    state->live = NULL;
    state->empty_returned = false;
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
    foreach_ptr(const ProxyBackendReport, report, pg_data_proxy_stream_reports(state->stream))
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
        MemoryContextDelete(state->context);
    }
}
