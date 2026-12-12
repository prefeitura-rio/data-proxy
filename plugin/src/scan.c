#include "postgres.h"
#include "pg_data_proxy.h"
#include "access/htup_details.h"
#include "access/reloptions.h"
#include "catalog/pg_extension.h"
#include "catalog/pg_foreign_table.h"
#include "catalog/pg_proc.h"
#include "catalog/pg_type.h"
#include "commands/defrem.h"
#include "commands/explain_format.h"
#include "commands/extension.h"
#include "executor/executor.h"
#include "executor/spi.h"
#include "foreign/fdwapi.h"
#include "foreign/foreign.h"
#include "funcapi.h"
#include "miscadmin.h"
#include "nodes/makefuncs.h"
#include "optimizer/cost.h"
#include "optimizer/optimizer.h"
#include "optimizer/pathnode.h"
#include "optimizer/planmain.h"
#include "optimizer/restrictinfo.h"
#include "parser/parse_func.h"
#include "parser/parsetree.h"
#include "utils/array.h"
#include "utils/builtins.h"
#include "utils/jsonb.h"
#include "utils/guc.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"
#include "utils/portal.h"
#include "utils/rel.h"
#include "utils/regproc.h"
#include "utils/syscache.h"
#include "utils/tuplestore.h"

/** Query-owned rows and iteration state for one foreign scan. */
typedef struct ProxyScan {
    Tuplestorestate *rows;
    TupleTableSlot *buffer;
    List *values;
    bool loaded;
} ProxyScan;

/** Allocate execution state without invoking the executor during EXPLAIN. */
void pg_data_proxy_begin_scan(ForeignScanState *node, int flags)
{
    ProxyScan *state;
    (void)flags;

    state = MemoryContextAllocZero(node->ss.ps.state->es_query_cxt, sizeof(*state));
    state->buffer = MakeSingleTupleTableSlot(node->ss.ss_ScanTupleSlot->tts_tupleDescriptor, &TTSOpsMinimalTuple);

    state->values = ExecInitExprList(((ForeignScan *)node->ss.ps.plan)->fdw_exprs, &node->ss.ps);

    node->fdw_state = state;
}

/** Report whether a reader column matches its foreign column by name, type and typmod. */
static bool reader_column_matches(Form_pg_attribute actual, Form_pg_attribute expected)
{
    bool type_matches =
        actual->atttypid == expected->atttypid || (actual->atttypid == TEXTOID && expected->atttypid == JSONBOID);

    return strcmp(NameStr(actual->attname), NameStr(expected->attname)) == 0 && type_matches &&
           (actual->atttypmod == -1 || actual->atttypmod == expected->atttypmod);
}

/** Raise the mismatch error for one reader column. */
static pg_noreturn void reader_mismatch(int position, Form_pg_attribute actual, Form_pg_attribute expected)
{
    ereport(ERROR, (errcode(ERRCODE_DATATYPE_MISMATCH),
                    errmsg("pg_data_proxy reader column %d \"%s\" does not match "
                           "foreign table column \"%s\"",
                           position + 1, NameStr(actual->attname), NameStr(expected->attname)),
                    errdetail("The reader returns %s. The foreign table declares %s.",
                              format_type_with_typemod(actual->atttypid, actual->atttypmod),
                              format_type_with_typemod(expected->atttypid, expected->atttypmod))));
}

/**
 * Require each reader column to match its foreign table column by position,
 * name and type. A reader may return text for a jsonb column, because the scan
 * converts text input. Typmods must also agree, so PostgreSQL enforces them
 * and not the reader. Collation is not compared: values cross as text and the
 * foreign column collation applies locally.
 */
static void check_reader_columns(TupleDesc reader, TupleDesc table)
{
    int position = 0;

    for (int attribute = 0; attribute < table->natts; attribute++) {
        Form_pg_attribute expected = TupleDescAttr(table, attribute);
        Form_pg_attribute actual;

        if (expected->attisdropped) {
            continue;
        }

        actual = TupleDescAttr(reader, position);
        if (!reader_column_matches(actual, expected)) {
            reader_mismatch(position, actual, expected);
        }

        position++;
    }
}

/** Everything that one scan needs while it reads SPI rows. */
typedef struct ScanLoad {
    ProxyScan *state;
    TupleDesc descriptor;
    MemoryContext row_context;
    Oid type;
    bool aggregated;
} ScanLoad;

/** Count the live foreign table columns. */
static int live_columns(TupleDesc descriptor)
{
    int columns = 0;

    for (int attribute = 0; attribute < descriptor->natts; attribute++) {
        if (!TupleDescAttr(descriptor, attribute)->attisdropped) {
            columns++;
        }
    }

    return columns;
}

/** Return the foreign table that this scan reads. An aggregate scan has no base relation, so the plan names it. */
static Oid scan_table(ForeignScanState *node, bool aggregated)
{
    const List *private = ((ForeignScan *)node->ss.ps.plan)->fdw_private;
    const List *metadata = aggregated ? list_nth(private, PROXY_PLAN_AGGREGATE) : NIL;

    return aggregated ? DatumGetObjectId(((Const *)list_nth(metadata, PROXY_AGG_TABLE))->constvalue)
                      : RelationGetRelid(node->ss.ss_currentRelation);
}

/** Choose the reader function of a foreign table for this scan. */
static Oid scan_function(Oid table, bool aggregated)
{
    return aggregated ? pg_data_proxy_aggregate_function(pg_data_proxy_table_option(table, "aggregate_function"))
                      : pg_data_proxy_executor_function(pg_data_proxy_table_option(table, "read_function"));
}

/** Build the statement that calls the reader and lets PostgreSQL convert its rows. A plain row goes through the text
 * form of the foreign table type. An aggregate row casts each element of its text array to the type of its output
 * column. */
static char *scan_statement(Oid function, const ScanLoad *load)
{
    StringInfoData sql;
    const char *reader =
        quote_qualified_identifier(get_namespace_name(get_func_namespace(function)), get_func_name(function));

    initStringInfo(&sql);

    if (!load->aggregated) {
        appendStringInfo(&sql, "SELECT ROW(r.*)::text::%s FROM %s($1) AS r", format_type_be_qualified(load->type),
                         reader);
        return sql.data;
    }

    appendStringInfoString(&sql, "SELECT r.result");
    for (int attribute = 0; attribute < load->descriptor->natts; attribute++) {
        Form_pg_attribute column = TupleDescAttr(load->descriptor, attribute);

        appendStringInfo(&sql, ", (r.result)[%d]::%s", attribute + 1,
                         format_type_with_typemod(column->atttypid, column->atttypmod));
    }

    appendStringInfo(&sql, " FROM %s($1) AS r", reader);
    return sql.data;
}

/** Raise an internal error for a reader that returns no result set. */
static pg_noreturn void executor_failure(const char *message)
{
    elog(ERROR, "%s", message);
}

/** Return the output columns of a reader. A reader with one OUT column has a scalar result type, and PostgreSQL gives
 * no descriptor for it, so the descriptor holds that column under the name that the function declares. */
static TupleDesc reader_columns(Oid function)
{
    TupleDesc columns = NULL;
    Oid result;
    const char *name;

    if (get_func_result_type(function, &result, &columns) == TYPEFUNC_COMPOSITE) {
        return columns;
    }

    name = get_func_result_name(function);
    if (name == NULL) {
        return NULL;
    }

    columns = CreateTemplateTupleDesc(1);
    TupleDescInitEntry(columns, 1, name, result, -1, 0);

    return columns;
}

/** Fail unless a plain reader has the columns of the foreign table. An aggregate reader has its own fixed shape. */
static void check_reader_shape(Oid function, const ScanLoad *load)
{
    TupleDesc reader;

    if (load->aggregated) {
        return;
    }

    reader = reader_columns(function);
    if (reader == NULL || reader->natts != live_columns(load->descriptor)) {
        ereport(ERROR, (errcode(ERRCODE_DATATYPE_MISMATCH), errmsg("pg_data_proxy executor column count does not "
                                                                   "match the foreign table")));
    }

    check_reader_columns(reader, load->descriptor);
    FreeTupleDesc(reader);
}

/** Store the foreign table row that PostgreSQL built from one reader row. */
static void store_plain_row(const ScanLoad *load, HeapTuple row)
{
    bool isnull;
    Datum value = SPI_getbinval(row, SPI_tuptable->tupdesc, 1, &isnull);
    HeapTupleHeader header;
    HeapTupleData tuple;

    if (isnull) {
        executor_failure("pg_data_proxy reader row converted to NULL");
    }

    header = DatumGetHeapTupleHeader(value);
    tuple = (HeapTupleData){.t_len = HeapTupleHeaderGetDatumLength(header), .t_data = header};
    tuplestore_puttuple(load->state->rows, &tuple);
}

/** Raise the error for an aggregate result that does not match the plan. */
static pg_noreturn void aggregate_mismatch(void)
{
    ereport(ERROR, (errcode(ERRCODE_DATATYPE_MISMATCH), errmsg("aggregate result width does not match the plan")));
}

/** Store one aggregate row. The first column holds the reader array, which must have one dimension and one element for
 * each output column. The other columns hold the casts of its elements. The casts carry no typmod, because the planner
 * gives an aggregate output column none. */
static void store_aggregate_row(const ScanLoad *load, HeapTuple row)
{
    TupleDesc shape = SPI_tuptable->tupdesc;
    const int natts = load->descriptor->natts;
    Datum *datums = palloc0_array(Datum, (Size)natts);
    bool *nulls = palloc0_array(bool, (Size)natts);
    bool isnull;
    Datum result = SPI_getbinval(row, shape, 1, &isnull);
    HeapTuple tuple;

    if (isnull) {
        aggregate_mismatch();
    }

    if (ARR_NDIM(DatumGetArrayTypeP(result)) != 1 || ARR_DIMS(DatumGetArrayTypeP(result))[0] != natts) {
        aggregate_mismatch();
    }

    for (int attribute = 0; attribute < natts; attribute++) {
        datums[attribute] = SPI_getbinval(row, shape, attribute + 2, &nulls[attribute]);
    }

    tuple = heap_form_tuple(load->descriptor, datums, nulls);
    tuplestore_puttuple(load->state->rows, tuple);
}

/** Fetch cursor batches until the reader has no more rows. */
static void read_cursor(const ScanLoad *load, Portal cursor)
{
    /* SELECT portals keep nested DuckDB reads out of the outer EXPLAIN. */
    for (;;) {
        SPI_cursor_fetch(cursor, true, PG_DATA_PROXY_FETCH_ROWS);

        if (SPI_processed == 0) {
            SPI_freetuptable(SPI_tuptable);
            return;
        }

        for (uint64 row = 0; row < SPI_processed; row++) {
            MemoryContext outer = MemoryContextSwitchTo(load->row_context);

            CHECK_FOR_INTERRUPTS();

            if (load->aggregated) {
                store_aggregate_row(load, SPI_tuptable->vals[row]);
            } else {
                store_plain_row(load, SPI_tuptable->vals[row]);
            }

            MemoryContextSwitchTo(outer);
            MemoryContextReset(load->row_context);
        }

        SPI_freetuptable(SPI_tuptable);
    }
}

/** Open the reader cursor and read every row. */
static void run_reader(const ScanLoad *load, const char *sql, Datum argument)
{
    Oid argument_type = JSONBOID;
    Portal cursor = SPI_cursor_open_with_args(NULL, sql, 1, &argument_type, &argument, NULL, true, 0);

    if (cursor == NULL || cursor->tupDesc == NULL) {
        executor_failure("pg_data_proxy executor did not return a SELECT result");
    }

    read_cursor(load, cursor);
    SPI_cursor_close(cursor);
}

/** Run the reader inside SPI and release SPI and the row context on success or error. */
static void run_in_spi(const ScanLoad *load, const char *sql, Datum argument, MemoryContext previous)
{
    if (SPI_connect() != SPI_OK_CONNECT) {
        elog(ERROR, "pg_data_proxy SPI_connect failed");
    }

    PG_TRY();
    {
        run_reader(load, sql, argument);
        SPI_finish();
        MemoryContextDelete(load->row_context);
    }
    PG_CATCH();
    {
        SPI_finish();
        MemoryContextDelete(load->row_context);
        tuplestore_end(load->state->rows);
        load->state->rows = NULL;

        MemoryContextSwitchTo(previous);
        PG_RE_THROW();
    }
    PG_END_TRY();
}

/** Convert SPI results into query-owned tuples; the tuplestore can spill. */
static void load_scan(ForeignScanState *node)
{
    ProxyScan *state = node->fdw_state;
    MemoryContext previous = MemoryContextSwitchTo(node->ss.ps.state->es_query_cxt);
    const List *private = ((ForeignScan *)node->ss.ps.plan)->fdw_private;
    ScanLoad load = {.state = state,
                     .descriptor = node->ss.ss_ScanTupleSlot->tts_tupleDescriptor,
                     .aggregated = list_nth(private, PROXY_PLAN_AGGREGATE) != NIL};
    const Oid table = scan_table(node, load.aggregated);
    const Oid function = scan_function(table, load.aggregated);
    Datum argument = JsonbPGetDatum(pg_data_proxy_scan_request(node, state->values));

    load.type = get_rel_type_id(table);
    check_reader_shape(function, &load);
    load.row_context = AllocSetContextCreate(CurrentMemoryContext, "pg_data_proxy row", 0,
                                             PG_DATA_PROXY_ROW_CONTEXT_BYTES, PG_DATA_PROXY_ROW_CONTEXT_BYTES);
    state->rows = tuplestore_begin_heap(true, false, work_mem);

    run_in_spi(&load, scan_statement(function, &load), argument, previous);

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
