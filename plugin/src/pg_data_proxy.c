#include "postgres.h"
#include "options.h"
#include "aggregates.h"
#include "ordering.h"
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

PG_MODULE_MAGIC_EXT(.name = "pg_data_proxy", .version = "1.0.0");
PG_FUNCTION_INFO_V1(pg_data_proxy_handler);
PG_FUNCTION_INFO_V1(pg_data_proxy_validator);

/** Query-owned rows and iteration state for one foreign scan. */
typedef struct ProxyScan {
    Tuplestorestate *rows;
    TupleTableSlot *buffer;
    List *values;
    bool loaded;
} ProxyScan;

/** Return the named foreign-table option, or NULL when absent. */
static const char *table_option(Oid relation, const char *name)
{
    ListCell *cell;

    foreach (cell, GetForeignTable(relation)->options) {
        DefElem *option = lfirst_node(DefElem, cell);
        if (strcmp(option->defname, name) == 0) {
            return defGetString(option);
        }
    }
    return NULL;
}

/** Raise an invalid-parameter error with a fixed message. */
static pg_noreturn void invalid_parameter(const char *message)
{
    ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE), errmsg("%s", message)));
}

/** Look up the schema-qualified reader that takes one jsonb request. */
static Oid reader_lookup(const char *name)
{
    Oid argument = JSONBOID;
    List *qualified;

    if (name == NULL) {
        invalid_parameter("read_function is required");
    }

    qualified = stringToQualifiedNameList(name, NULL);
    if (list_length(qualified) != 2) {
        invalid_parameter("read_function must be schema-qualified");
    }

    return LookupFuncName(qualified, 1, &argument, false);
}

/** Report whether the reader is a stable SECURITY DEFINER set-returning function of the extension owner. */
static bool reader_trusted(Oid function)
{
    HeapTuple extension_tuple =
        SearchSysCache1(EXTENSIONOID, ObjectIdGetDatum(get_extension_oid("pg_data_proxy", false)));
    HeapTuple function_tuple = SearchSysCache1(PROCOID, ObjectIdGetDatum(function));
    Form_pg_extension extension_row;
    Form_pg_proc function_row;
    bool trusted;

    if (!HeapTupleIsValid(extension_tuple) || !HeapTupleIsValid(function_tuple)) {
        elog(ERROR, "pg_data_proxy catalog lookup failed");
    }

    extension_row = (Form_pg_extension)GETSTRUCT(extension_tuple);
    function_row = (Form_pg_proc)GETSTRUCT(function_tuple);
    trusted = function_row->pronamespace == extension_row->extnamespace &&
              function_row->proowner == extension_row->extowner && function_row->prosecdef &&
              function_row->provolatile == PROVOLATILE_STABLE && function_row->proretset &&
              (function_row->prorettype == RECORDOID || get_typtype(function_row->prorettype) != TYPTYPE_PSEUDO);

    ReleaseSysCache(function_tuple);
    ReleaseSysCache(extension_tuple);

    return trusted;
}

/** Resolve a stable, owner-controlled reader in the extension schema. */
static Oid executor_function(const char *name)
{
    Oid function = reader_lookup(name);
    bool trusted = reader_trusted(function);

    if (get_func_result_type(function, NULL, NULL) == TYPEFUNC_RECORD) {
        invalid_parameter("read_function must have a fixed result row type");
    }

    if (!trusted) {
        ereport(ERROR, (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
                        errmsg("read_function must be a stable SECURITY DEFINER set-returning "
                               "function owned by the extension owner in the extension schema")));
    }

    return function;
}

/** Require one named text-array carrier column for variable aggregate results.
 */
static Oid aggregate_function(const char *name)
{
    Oid function;
    Oid result;
    const char *column;

    if (name == NULL) {
        invalid_parameter("aggregate_function is required");
    }

    function = executor_function(name);
    get_func_result_type(function, &result, NULL);
    column = get_func_result_name(function);

    if (result != TEXTARRAYOID || column == NULL || strcmp(column, "result") != 0) {
        invalid_parameter("aggregate_function must return TABLE(result text[])");
    }

    return function;
}

/** Offer aggregate paths only through an explicitly trusted aggregate callback.
 */
static void upper_paths(PlannerInfo *root, UpperRelationKind stage, RelOptInfo *input, RelOptInfo *output, void *extra)
{
    const RangeTblEntry *entry;
    const char *configured;
    bool enabled = false;
    (void)extra;

    if (stage != UPPERREL_GROUP_AGG || input->reloptkind != RELOPT_BASEREL) {
        return;
    }

    entry = rt_fetch((int)input->relid, root->parse->rtable);
    configured = table_option(entry->relid, "aggregation");
    if (configured == NULL || !parse_bool(configured, &enabled) || !enabled) {
        return;
    }

    aggregate_function(table_option(entry->relid, "aggregate_function"));
    pg_data_proxy_add_aggregate_path(root, input, entry->relid, output);
}

/**
 * Reject forced DuckDB execution before planning a scan. With the setting on,
 * a scan hung and ignored cancellation and termination. The cause is not
 * established. Every thread of the stuck backend waited on a futex.
 */
static void reject_forced_execution(void)
{
    const char *forced = GetConfigOption("duckdb.force_execution", true, false);
    bool enabled;

    if (forced != NULL && parse_bool(forced, &enabled) && enabled) {
        ereport(ERROR, (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
                        errmsg("duckdb.force_execution is not supported on pg_data_proxy "
                               "foreign tables"),
                        errhint("Set duckdb.force_execution to off. The foreign table "
                                "already pushes supported work to DuckDB.")));
    }
}

/** Estimate rows from public configuration without querying caller data. */
static void relation_size(PlannerInfo *root, RelOptInfo *relation, Oid oid)
{
    const char *configured = table_option(oid, "rows");
    double rows = PG_DATA_PROXY_DEFAULT_ROWS;
    (void)root;

    reject_forced_execution();

    if (configured != NULL && !pg_data_proxy_parse_rows(configured, &rows)) {
        ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE), errmsg("invalid public row estimate")));
    }

    relation->tuples = rows;
    relation->rows = clamp_row_est(rows);
}

/** Offer a read-only scan with all SQL predicates retained in PostgreSQL. */
static void relation_paths(PlannerInfo *root, RelOptInfo *relation, Oid oid)
{
    Cost startup = PG_DATA_PROXY_STARTUP_COST;
    Cost total = startup + (relation->rows * cpu_tuple_cost);
    const char *configured = table_option(oid, "ordering");
    bool ordering = false;

    add_path(relation, (Path *)create_foreignscan_path(root, relation, NULL, relation->rows, 0, startup, total, NIL,
                                                       NULL, NULL, NIL, NIL));

    if (configured != NULL && !parse_bool(configured, &ordering)) {
        ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE), errmsg("invalid ordering option")));
    }

    if (ordering && root->query_pathkeys != NIL) {
        Oid function = executor_function(table_option(oid, "read_function"));
        TupleDesc output = NULL;
        List *keys = NIL;

        if (get_func_result_type(function, NULL, &output) == TYPEFUNC_COMPOSITE) {
            keys = pg_data_proxy_order_keys(root, relation, oid, output);
        }

        if (output != NULL) {
            FreeTupleDesc(output);
        }

        if (keys != NIL) {
            /* Charge public sort overhead without consulting source data. */
            add_path(relation, (Path *)create_foreignscan_path(root, relation, NULL, relation->rows, 0,
                                                               startup * PG_DATA_PROXY_SORT_COST_FACTOR,
                                                               total * PG_DATA_PROXY_SORT_COST_FACTOR,
                                                               root->query_pathkeys, NULL, NULL, NIL, keys));
        }
    }
}

/** Add eligible candidates while retaining every local qualification. */
static ForeignScan *scan_plan(PlannerInfo *root, RelOptInfo *relation, Oid oid, ForeignPath *path, List *target_list,
                              List *clauses, Plan *outer_plan)
{
    List *values;
    List *predicates;
    (void)root;

    if (relation->reloptkind == RELOPT_UPPER_REL) {
        List *metadata = path->fdw_private;
        const List *filters = list_nth(metadata, PROXY_AGG_FILTERS);

        return make_foreignscan(target_list, NIL, 0, lsecond(filters), list_make3(linitial(filters), NIL, metadata),
                                list_nth(metadata, PROXY_AGG_TLIST), NIL, outer_plan);
    }

    predicates = pg_data_proxy_plan_predicates(relation, oid, clauses, &values);

    return make_foreignscan(target_list, extract_actual_clauses(clauses, false), relation->relid, values,
                            list_make2(predicates, path->fdw_private), NIL, NIL, outer_plan);
}

/** Allocate execution state without invoking the executor during EXPLAIN. */
static void begin_scan(ForeignScanState *node, int flags)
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
    AttInMetadata *input;
    ProxyColumnMode *modes;
    FmgrInfo *outputs;
    Datum *datums;
    bool *nulls;
} ProxyConversion;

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

    for (attribute = 0; attribute < table->natts; attribute++) {
        Datum value;
        bool isnull;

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
            char *text = OutputFunctionCall(&outputs[attribute], value);

            datums[attribute] = InputFunctionCall(&input->attinfuncs[attribute], text, input->attioparams[attribute],
                                                  input->atttypmods[attribute]);
        }
    }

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

/** Choose the reader function and the table for this scan. */
static Oid scan_function(ForeignScanState *node, bool aggregated)
{
    const List *private = ((ForeignScan *)node->ss.ps.plan)->fdw_private;
    const List *metadata = aggregated ? lthird(private) : NIL;
    Oid table = aggregated ? DatumGetObjectId(((Const *)list_nth(metadata, PROXY_AGG_TABLE))->constvalue)
                           : RelationGetRelid(node->ss.ss_currentRelation);

    return aggregated ? aggregate_function(table_option(table, "aggregate_function"))
                      : executor_function(table_option(table, "read_function"));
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

    tuple = BuildTupleFromCStrings(load->input, values);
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
static ProxyConversion new_conversion(TupleDesc descriptor, AttInMetadata *input)
{
    Size natts = (Size)descriptor->natts;

    return (ProxyConversion){.table = descriptor,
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
                     .aggregated = list_length(private) > 2};
    const char *sql = scan_statement(scan_function(node, load.aggregated));
    Datum argument = JsonbPGetDatum(pg_data_proxy_scan_request(node, state->values));

    load.conversion = new_conversion(descriptor, load.input);
    load.row_context = AllocSetContextCreate(CurrentMemoryContext, "pg_data_proxy row", 0,
                                             PG_DATA_PROXY_ROW_CONTEXT_BYTES, PG_DATA_PROXY_ROW_CONTEXT_BYTES);
    state->rows = tuplestore_begin_heap(true, false, work_mem);

    run_in_spi(&load, sql, argument, previous);

    tuplestore_rescan(state->rows);
    state->loaded = true;

    MemoryContextSwitchTo(previous);
}

/** Return one row, retaining spilled tuples in the query memory context. */
static TupleTableSlot *iterate_scan(ForeignScanState *node)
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
static void rescan(ForeignScanState *node)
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
static void end_scan(ForeignScanState *node)
{
    ProxyScan *state = node->fdw_state;

    if (state != NULL) {
        rescan(node);
        ExecDropSingleTupleTableSlot(state->buffer);
    }
}

/** Explain execution placement without exposing caller data or running SPI. */
static void explain_scan(ForeignScanState *node, struct ExplainState *explain)
{
    const List *private = ((ForeignScan *)node->ss.ps.plan)->fdw_private;
    int candidates = list_length(linitial(private));
    bool aggregated = list_length(private) > 2;
    const char *predicates;

    ExplainPropertyText("pg_data_proxy aggregation", aggregated ? "DuckDB; complete groups" : "PostgreSQL-local",
                        explain);

    ExplainPropertyInteger("pg_data_proxy ordering keys", NULL, list_length(lsecond(private)), explain);

    ExplainPropertyInteger("pg_data_proxy predicate candidates", NULL, candidates, explain);
    ExplainPropertyText("pg_data_proxy execution", "private SPI executor", explain);
    if (aggregated) {
        predicates = "complete remote aggregate input";
    } else if (candidates == 0) {
        predicates = "PostgreSQL-local";
    } else {
        predicates = "candidate pushdown; PostgreSQL recheck";
    }

    ExplainPropertyText("pg_data_proxy predicates", predicates, explain);
}

/** Register the supported read-only PostgreSQL FDW callbacks. */
Datum pg_data_proxy_handler(PG_FUNCTION_ARGS)
{
    FdwRoutine *routine = makeNode(FdwRoutine);

    (void)fcinfo;

    routine->GetForeignRelSize = relation_size;
    routine->GetForeignPaths = relation_paths;
    routine->GetForeignPlan = scan_plan;
    routine->GetForeignUpperPaths = upper_paths;
    routine->BeginForeignScan = begin_scan;
    routine->IterateForeignScan = iterate_scan;
    routine->ReScanForeignScan = rescan;
    routine->EndForeignScan = end_scan;
    routine->ExplainForeignScan = explain_scan;
    PG_RETURN_POINTER(routine);
}

/** Option names that the validator has already accepted for one foreign table. */
typedef struct SeenOptions {
    bool read;
    bool rows;
    bool ordering;
    bool aggregate;
    bool aggregation;
    bool aggregation_enabled;
} SeenOptions;

/** Report whether the name is a supported option. */
static bool option_known(const char *name)
{
    static const char *const names[] = {"read_function", "rows", "ordering", "aggregate_function", "aggregation"};

    for (size_t i = 0; i < lengthof(names); i++) {
        if (strcmp(name, names[i]) == 0) {
            return true;
        }
    }

    return false;
}

/** Accept the read function once. */
static void validate_read(DefElem *option, SeenOptions *seen)
{
    if (seen->read) {
        invalid_parameter("duplicate read_function option");
    }

    seen->read = true;
    executor_function(defGetString(option));
}

/** Accept the aggregate function once. */
static void validate_aggregate(DefElem *option, SeenOptions *seen)
{
    if (seen->aggregate) {
        invalid_parameter("duplicate aggregate_function option");
    }

    aggregate_function(defGetString(option));
    seen->aggregate = true;
}

/** Accept the aggregation switch once. */
static void validate_aggregation(DefElem *option, SeenOptions *seen)
{
    if (seen->aggregation || !parse_bool(defGetString(option), &seen->aggregation_enabled)) {
        invalid_parameter("invalid or duplicate aggregation option");
    }

    seen->aggregation = true;
}

/** Accept the ordering switch once. */
static void validate_ordering(DefElem *option, SeenOptions *seen)
{
    bool enabled;

    if (seen->ordering || !parse_bool(defGetString(option), &enabled)) {
        invalid_parameter("invalid or duplicate ordering option");
    }

    seen->ordering = true;
}

/** Accept the public row estimate once. */
static void validate_rows(DefElem *option, SeenOptions *seen)
{
    double rows;

    if (seen->rows || !pg_data_proxy_parse_rows(defGetString(option), &rows)) {
        invalid_parameter("invalid or duplicate public row estimate");
    }

    seen->rows = true;
}

/** Validate one option and record that it was seen. */
static void validate_option(DefElem *option, SeenOptions *seen)
{
    if (strcmp(option->defname, "read_function") == 0) {
        validate_read(option, seen);
    } else if (strcmp(option->defname, "aggregate_function") == 0) {
        validate_aggregate(option, seen);
    } else if (strcmp(option->defname, "aggregation") == 0) {
        validate_aggregation(option, seen);
    } else if (strcmp(option->defname, "ordering") == 0) {
        validate_ordering(option, seen);
    } else {
        validate_rows(option, seen);
    }
}

/** Reject a foreign table that lacks its reader or enables aggregation without an aggregate reader. */
static void validate_required(Oid context, const SeenOptions *seen)
{
    if (context == ForeignTableRelationId && !seen->read) {
        invalid_parameter("read_function is required");
    }

    if (seen->aggregation_enabled && !seen->aggregate) {
        invalid_parameter("aggregation requires aggregate_function");
    }
}

/** Accept only trusted executor bindings and finite public row estimates. */
Datum pg_data_proxy_validator(PG_FUNCTION_ARGS)
{
    List *options = untransformRelOptions(PG_GETARG_DATUM(0));
    Oid context = PG_GETARG_OID(1);
    SeenOptions seen = {0};
    const ListCell *cell;

    foreach (cell, options) {
        DefElem *option = lfirst_node(DefElem, cell);

        if (context != ForeignTableRelationId || !option_known(option->defname)) {
            ereport(ERROR, (errcode(ERRCODE_FDW_INVALID_OPTION_NAME),
                            errmsg("invalid pg_data_proxy option: %s", option->defname)));
        }

        validate_option(option, &seen);
    }

    validate_required(context, &seen);
    PG_RETURN_VOID();
}
