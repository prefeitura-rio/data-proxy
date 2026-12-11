#include "postgres.h"
#include "scan.h"
#include "options.h"
#include "plan.h"
#include "aggregates.h"
#include "predicates.h"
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

/** How one foreign column receives its value from the reader row. */
typedef enum ProxyColumnMode { PROXY_COLUMN_SKIP, PROXY_COLUMN_COPY, PROXY_COLUMN_TEXT } ProxyColumnMode;

/** Per-scan conversion plan and reusable arrays for reader rows. */
typedef struct ProxyConversion {
    TupleDesc reader;
    TupleDesc table;
    const char *relation;
    AttInMetadata *input;
    ProxyColumnMode *modes;
    FmgrInfo *outputs;
    Datum *datums;
    bool *nulls;
} ProxyConversion;

/** Where a row conversion stands, for the error context line. The attribute is -1 outside a conversion. */
typedef struct ConversionPosition {
    const ProxyConversion *conversion;
    int attribute;
    bool aggregated;
} ConversionPosition;

/** Name the column and the foreign table of a failed conversion, as postgres_fdw does. An aggregate result has no
 * column names, so it gives the position. */
static void conversion_error_callback(void *argument)
{
    const ConversionPosition *position = argument;
    const ProxyConversion *conversion = position->conversion;

    (void)argument;

    if (position->attribute < 0) {
        return;
    }

    if (position->aggregated) {
        errcontext("column %d of the aggregate result of foreign table \"%s\"", position->attribute + 1,
                   conversion->relation);
    } else {
        errcontext("column \"%s\" of foreign table \"%s\"",
                   NameStr(TupleDescAttr(conversion->table, position->attribute)->attname), conversion->relation);
    }
}

/**
 * Choose a conversion for each live foreign column once per scan. The reader
 * value is copied only when it already has the foreign type OID and typmod and
 * the type is not a domain. Domains and typmod coercions keep text conversion,
 * so their input functions still enforce constraints. A reader text value for
 * a jsonb column also converts through text.
 */
static void choose_column_modes(ProxyConversion *conversion)
{
    TupleDesc reader = conversion->reader;
    TupleDesc table = conversion->table;
    ProxyColumnMode *modes = conversion->modes;
    FmgrInfo *outputs = conversion->outputs;
    int position = 0;
    int attribute;

    for (attribute = 0; attribute < table->natts; attribute++) {
        Form_pg_attribute expected = TupleDescAttr(table, attribute);
        Form_pg_attribute actual;
        Oid output;
        bool varlena;

        if (expected->attisdropped) {
            modes[attribute] = PROXY_COLUMN_SKIP;
            continue;
        }

        actual = TupleDescAttr(reader, position++);

        if (actual->atttypid == expected->atttypid && actual->atttypmod == expected->atttypmod &&
            get_typtype(expected->atttypid) != TYPTYPE_DOMAIN) {
            modes[attribute] = PROXY_COLUMN_COPY;
            continue;
        }

        modes[attribute] = PROXY_COLUMN_TEXT;
        getTypeOutputInfo(actual->atttypid, &output, &varlena);
        fmgr_info(output, &outputs[attribute]);
    }
}

/**
 * Build one table tuple from a reader row in the current memory context. COPY
 * columns keep the reader Datum. heap_form_tuple copies it, and a full detoast
 * removes external and compressed storage that the tuplestore must not keep.
 * TEXT columns follow BuildTupleFromCStrings: a NULL skips the input function.
 */
static HeapTuple scan_row(HeapTuple row, const ProxyConversion *conversion)
{
    TupleDesc table = conversion->table;
    const ProxyColumnMode *modes = conversion->modes;
    FmgrInfo *outputs = conversion->outputs;
    AttInMetadata *input = conversion->input;
    Datum *datums = conversion->datums;
    bool *nulls = conversion->nulls;
    int position = 1;
    int attribute;
    ConversionPosition where = {.conversion = conversion, .attribute = -1};
    ErrorContextCallback callback = {
        .previous = error_context_stack, .callback = conversion_error_callback, .arg = &where};

    error_context_stack = &callback;

    for (attribute = 0; attribute < table->natts; attribute++) {
        Datum value;
        bool isnull;

        where.attribute = attribute;

        if (modes[attribute] == PROXY_COLUMN_SKIP) {
            datums[attribute] = (Datum)0;
            nulls[attribute] = true;
            continue;
        }

        value = SPI_getbinval(row, conversion->reader, position++, &isnull);
        nulls[attribute] = isnull;

        if (modes[attribute] == PROXY_COLUMN_COPY) {
            datums[attribute] = value;
            if (!isnull && TupleDescAttr(table, attribute)->attlen == -1) {
                datums[attribute] = PointerGetDatum(PG_DETOAST_DATUM(value));
            }
        } else if (isnull) {
            datums[attribute] = (Datum)0;
        } else {
            /* InputFunctionCall takes a mutable string, and cppcheck cannot see that use. */
            // cppcheck-suppress [constVariablePointer, unreadVariable]
            char *rendered = OutputFunctionCall(&outputs[attribute], value);

            datums[attribute] = InputFunctionCall(&input->attinfuncs[attribute], rendered,
                                                  input->attioparams[attribute], input->atttypmods[attribute]);
        }
    }

    error_context_stack = callback.previous;

    return heap_form_tuple(table, datums, nulls);
}

/** Everything that one scan needs while it reads SPI rows. */
typedef struct ScanLoad {
    ProxyScan *state;
    TupleDesc descriptor;
    AttInMetadata *input;
    MemoryContext row_context;
    ProxyConversion conversion;
    int columns;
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

/** Build the statement that calls the reader with one jsonb request. */
static char *scan_statement(Oid function)
{
    char *qualified =
        quote_qualified_identifier(get_namespace_name(get_func_namespace(function)), get_func_name(function));

    return psprintf("SELECT * FROM %s($1)", qualified);
}

/** Fail unless the reader result has the shape that this scan converts. */
static void check_cursor_shape(const ScanLoad *load, TupleDesc shape)
{
    bool wrong_plain = !load->aggregated && shape->natts != load->columns;
    bool wrong_aggregate = load->aggregated && (shape->natts != 1 || TupleDescAttr(shape, 0)->atttypid != TEXTARRAYOID);

    if (wrong_plain || wrong_aggregate) {
        ereport(ERROR, (errcode(ERRCODE_DATATYPE_MISMATCH), errmsg("pg_data_proxy executor column count does not "
                                                                   "match the foreign table")));
    }
}

/** Convert one reader row into a table tuple and store it. */
static void store_plain_row(const ScanLoad *load, HeapTuple row)
{
    MemoryContext outer = MemoryContextSwitchTo(load->row_context);
    HeapTuple tuple = scan_row(row, &load->conversion);

    MemoryContextSwitchTo(outer);
    tuplestore_puttuple(load->state->rows, tuple);
    MemoryContextReset(load->row_context);
}

/** Read the text array that carries one aggregate row. */
static ArrayType *aggregate_array(HeapTuple row)
{
    bool isnull;
    Datum value = SPI_getbinval(row, SPI_tuptable->tupdesc, 1, &isnull);

    if (isnull) {
        ereport(ERROR, (errcode(ERRCODE_DATATYPE_MISMATCH), errmsg("aggregate result array must not be NULL")));
    }

    return DatumGetArrayTypeP(value);
}

/** Build a tuple from the text of each aggregate column. A NULL string is a NULL value. Each input function runs with
 * the position of its column in the error context. */
static HeapTuple aggregate_tuple(const ScanLoad *load, char *const *values)
{
    const AttInMetadata *input = load->input;
    const int natts = load->descriptor->natts;
    Datum *datums = palloc0_array(Datum, (Size)natts);
    bool *nulls = palloc0_array(bool, (Size)natts);
    ConversionPosition where = {.conversion = &load->conversion, .attribute = -1, .aggregated = true};
    ErrorContextCallback callback = {
        .previous = error_context_stack, .callback = conversion_error_callback, .arg = &where};
    HeapTuple tuple;

    error_context_stack = &callback;

    for (int attribute = 0; attribute < natts; attribute++) {
        where.attribute = attribute;
        nulls[attribute] = values[attribute] == NULL;

        if (!nulls[attribute]) {
            datums[attribute] = InputFunctionCall(&input->attinfuncs[attribute], values[attribute],
                                                  input->attioparams[attribute], input->atttypmods[attribute]);
        }
    }

    error_context_stack = callback.previous;
    tuple = heap_form_tuple(load->descriptor, datums, nulls);
    pfree(datums);
    pfree(nulls);

    return tuple;
}

/** Convert one aggregate array into a table tuple and store it. */
static void store_aggregate_row(const ScanLoad *load, HeapTuple row)
{
    int natts = load->descriptor->natts;
    char **values = palloc0_array(char *, (Size)natts);
    ArrayType *array = aggregate_array(row);
    Datum *elements;
    bool *element_nulls;
    int count;
    HeapTuple tuple;

    deconstruct_array_builtin(array, TEXTOID, &elements, &element_nulls, &count);
    if (ARR_NDIM(array) != 1 || count != load->columns) {
        ereport(ERROR, (errcode(ERRCODE_DATATYPE_MISMATCH), errmsg("aggregate result width does not match the plan")));
    }

    for (int attribute = 0; attribute < natts; attribute++) {
        if (!element_nulls[attribute]) {
            values[attribute] = TextDatumGetCString(elements[attribute]);
        }
    }
    pfree(elements);
    pfree(element_nulls);

    tuple = aggregate_tuple(load, values);
    tuplestore_puttuple(load->state->rows, tuple);
    heap_freetuple(tuple);

    for (int attribute = 0; attribute < natts; attribute++) {
        if (values[attribute] != NULL) {
            pfree(values[attribute]);
        }
    }

    pfree((void *)values);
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
            CHECK_FOR_INTERRUPTS();

            if (load->aggregated) {
                store_aggregate_row(load, SPI_tuptable->vals[row]);
            } else {
                store_plain_row(load, SPI_tuptable->vals[row]);
            }
        }

        SPI_freetuptable(SPI_tuptable);
    }
}

/** Raise an internal error for a reader that returns no result set. */
static pg_noreturn void executor_failure(const char *message)
{
    elog(ERROR, "%s", message);
}

/** Open the reader cursor, check its shape and read every row. */
static void run_reader(ScanLoad *load, const char *sql, Datum argument)
{
    Oid argument_type = JSONBOID;
    Portal cursor = SPI_cursor_open_with_args(NULL, sql, 1, &argument_type, &argument, NULL, true, 0);

    if (cursor == NULL || cursor->tupDesc == NULL) {
        executor_failure("pg_data_proxy executor did not return a SELECT result");
    }

    check_cursor_shape(load, cursor->tupDesc);

    if (!load->aggregated) {
        check_reader_columns(cursor->tupDesc, load->descriptor);
        load->conversion.reader = cursor->tupDesc;
        choose_column_modes(&load->conversion);
    }

    read_cursor(load, cursor);
    SPI_cursor_close(cursor);
}

/** Run the reader inside SPI and release SPI and the row context on success or error. */
static void run_in_spi(ScanLoad *load, const char *sql, Datum argument, MemoryContext previous)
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

/** Allocate the per-scan conversion plan and its reusable arrays. */
static ProxyConversion new_conversion(TupleDesc descriptor, AttInMetadata *input, const char *relation)
{
    Size natts = (Size)descriptor->natts;

    return (ProxyConversion){.table = descriptor,
                             .relation = relation,
                             .input = input,
                             .modes = palloc0_array(ProxyColumnMode, natts),
                             .outputs = palloc0_array(FmgrInfo, natts),
                             .datums = palloc0_array(Datum, natts),
                             .nulls = palloc0_array(bool, natts)};
}

/** Convert SPI results into query-owned tuples; the tuplestore can spill. */
static void load_scan(ForeignScanState *node)
{
    ProxyScan *state = node->fdw_state;
    TupleDesc descriptor = node->ss.ss_ScanTupleSlot->tts_tupleDescriptor;
    MemoryContext previous = MemoryContextSwitchTo(node->ss.ps.state->es_query_cxt);
    const List *private = ((ForeignScan *)node->ss.ps.plan)->fdw_private;
    ScanLoad load = {.state = state,
                     .descriptor = descriptor,
                     .input = TupleDescGetAttInMetadata(descriptor),
                     .columns = live_columns(descriptor),
                     .aggregated = list_nth(private, PROXY_PLAN_AGGREGATE) != NIL};
    const Oid table = scan_table(node, load.aggregated);
    const char *sql = scan_statement(scan_function(table, load.aggregated));
    Datum argument = JsonbPGetDatum(pg_data_proxy_scan_request(node, state->values));

    load.conversion = new_conversion(descriptor, load.input, get_rel_name(table));
    load.row_context = AllocSetContextCreate(CurrentMemoryContext, "pg_data_proxy row", 0,
                                             PG_DATA_PROXY_ROW_CONTEXT_BYTES, PG_DATA_PROXY_ROW_CONTEXT_BYTES);
    state->rows = tuplestore_begin_heap(true, false, work_mem);

    run_in_spi(&load, sql, argument, previous);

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
