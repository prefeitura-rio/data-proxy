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
static const char *table_option(Oid relation, const char *name) {
  ListCell *cell;

  foreach (cell, GetForeignTable(relation)->options) {
    DefElem *option = lfirst_node(DefElem, cell);
    if (strcmp(option->defname, name) == 0)
      return defGetString(option);
  }
  return NULL;
}

/** Resolve a stable, owner-controlled reader in the extension schema. */
static Oid executor_function(const char *name) {
  List *qualified;
  Oid argument = JSONBOID;
  Oid function;
  Oid extension = get_extension_oid("pg_data_proxy", false);
  HeapTuple extension_tuple;
  HeapTuple function_tuple;
  Form_pg_extension extension_row;
  Form_pg_proc function_row;
  bool trusted;

  if (name == NULL)
    ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                    errmsg("read_function is required")));

  qualified = stringToQualifiedNameList(name, NULL);
  if (list_length(qualified) != 2)
    ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                    errmsg("read_function must be schema-qualified")));

  function = LookupFuncName(qualified, 1, &argument, false);
  extension_tuple = SearchSysCache1(EXTENSIONOID, ObjectIdGetDatum(extension));
  function_tuple = SearchSysCache1(PROCOID, ObjectIdGetDatum(function));
  if (!HeapTupleIsValid(extension_tuple) || !HeapTupleIsValid(function_tuple))
    elog(ERROR, "pg_data_proxy catalog lookup failed");

  extension_row = (Form_pg_extension)GETSTRUCT(extension_tuple);
  function_row = (Form_pg_proc)GETSTRUCT(function_tuple);
  trusted = function_row->pronamespace == extension_row->extnamespace &&
            function_row->proowner == extension_row->extowner &&
            function_row->prosecdef &&
            function_row->provolatile == PROVOLATILE_STABLE &&
            function_row->proretset &&
            (function_row->prorettype == RECORDOID ||
             get_typtype(function_row->prorettype) != TYPTYPE_PSEUDO);

  ReleaseSysCache(function_tuple);
  ReleaseSysCache(extension_tuple);

  if (get_func_result_type(function, NULL, NULL) == TYPEFUNC_RECORD)
    ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                    errmsg("read_function must have a fixed result row type")));

  if (!trusted)
    ereport(
        ERROR,
        (errcode(ERRCODE_INSUFFICIENT_PRIVILEGE),
         errmsg(
             "read_function must be a stable SECURITY DEFINER set-returning "
             "function owned by the extension owner in the extension schema")));

  return function;
}

/** Require one named text-array carrier column for variable aggregate results.
 */
static Oid aggregate_function(const char *name) {
  Oid function;
  Oid result;
  char *column;

  if (name == NULL)
    ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                    errmsg("aggregate_function is required")));

  function = executor_function(name);
  get_func_result_type(function, &result, NULL);
  column = get_func_result_name(function);

  if (result != TEXTARRAYOID || column == NULL || strcmp(column, "result") != 0)
    ereport(ERROR,
            (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
             errmsg("aggregate_function must return TABLE(result text[])")));

  return function;
}

/** Offer aggregate paths only through an explicitly trusted aggregate callback.
 */
static void upper_paths(PlannerInfo *root, UpperRelationKind stage,
                        RelOptInfo *input, RelOptInfo *output, void *extra) {
  RangeTblEntry *entry;
  const char *configured;
  bool enabled = false;
  (void)extra;

  if (stage != UPPERREL_GROUP_AGG || input->reloptkind != RELOPT_BASEREL)
    return;

  entry = rt_fetch(input->relid, root->parse->rtable);
  configured = table_option(entry->relid, "aggregation");
  if (configured == NULL || !parse_bool(configured, &enabled) || !enabled)
    return;

  aggregate_function(table_option(entry->relid, "aggregate_function"));
  pg_data_proxy_add_aggregate_path(root, input, entry->relid, output);
}

/**
 * Reject forced DuckDB execution before planning a scan. With the setting on,
 * a scan hung and ignored cancellation and termination. The cause is not
 * established. Every thread of the stuck backend waited on a futex.
 */
static void reject_forced_execution(void) {
  const char *forced = GetConfigOption("duckdb.force_execution", true, false);
  bool enabled;

  if (forced != NULL && parse_bool(forced, &enabled) && enabled)
    ereport(ERROR,
            (errcode(ERRCODE_FEATURE_NOT_SUPPORTED),
             errmsg("duckdb.force_execution is not supported on pg_data_proxy "
                    "foreign tables"),
             errhint("Set duckdb.force_execution to off. The foreign table "
                     "already pushes supported work to DuckDB.")));
}

/** Estimate rows from public configuration without querying caller data. */
static void relation_size(PlannerInfo *root, RelOptInfo *relation, Oid oid) {
  const char *configured = table_option(oid, "rows");
  double rows = PG_DATA_PROXY_DEFAULT_ROWS;
  (void)root;

  reject_forced_execution();

  if (configured != NULL && !pg_data_proxy_parse_rows(configured, &rows))
    ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                    errmsg("invalid public row estimate")));

  relation->tuples = rows;
  relation->rows = clamp_row_est(rows);
}

/** Offer a read-only scan with all SQL predicates retained in PostgreSQL. */
static void relation_paths(PlannerInfo *root, RelOptInfo *relation, Oid oid) {
  Cost startup = 10;
  Cost total = startup + relation->rows * cpu_tuple_cost;
  const char *configured = table_option(oid, "ordering");
  bool ordering = false;

  add_path(relation, (Path *)create_foreignscan_path(
                         root, relation, NULL, relation->rows, 0, startup,
                         total, NIL, NULL, NULL, NIL, NIL));

  if (configured != NULL && !parse_bool(configured, &ordering))
    ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                    errmsg("invalid ordering option")));

  if (ordering && root->query_pathkeys != NIL) {
    Oid function = executor_function(table_option(oid, "read_function"));
    TupleDesc output = NULL;
    List *keys = NIL;

    if (get_func_result_type(function, NULL, &output) == TYPEFUNC_COMPOSITE)
      keys = pg_data_proxy_order_keys(root, relation, oid, output);

    if (output != NULL)
      FreeTupleDesc(output);

    if (keys != NIL) {
      /* Charge public sort overhead without consulting source data. */
      add_path(relation,
               (Path *)create_foreignscan_path(
                   root, relation, NULL, relation->rows, 0, startup * 1.2,
                   total * 1.2, root->query_pathkeys, NULL, NULL, NIL, keys));
    }
  }
}

/** Add eligible candidates while retaining every local qualification. */
static ForeignScan *scan_plan(PlannerInfo *root, RelOptInfo *relation, Oid oid,
                              ForeignPath *path, List *target_list,
                              List *clauses, Plan *outer_plan) {
  List *values;
  List *predicates;
  (void)root;

  if (relation->reloptkind == RELOPT_UPPER_REL) {
    List *metadata = path->fdw_private;
    List *filters = list_nth(metadata, PROXY_AGG_FILTERS);

    return make_foreignscan(target_list, NIL, 0, lsecond(filters),
                            list_make3(linitial(filters), NIL, metadata),
                            list_nth(metadata, PROXY_AGG_TLIST), NIL,
                            outer_plan);
  }

  predicates = pg_data_proxy_plan_predicates(relation, oid, clauses, &values);

  return make_foreignscan(
      target_list, extract_actual_clauses(clauses, false), relation->relid,
      values, list_make2(predicates, path->fdw_private), NIL, NIL, outer_plan);
}

/** Allocate execution state without invoking the executor during EXPLAIN. */
static void begin_scan(ForeignScanState *node, int flags) {
  ProxyScan *state;
  (void)flags;

  state =
      MemoryContextAllocZero(node->ss.ps.state->es_query_cxt, sizeof(*state));
  state->buffer = MakeSingleTupleTableSlot(
      node->ss.ss_ScanTupleSlot->tts_tupleDescriptor, &TTSOpsMinimalTuple);

  state->values = ExecInitExprList(((ForeignScan *)node->ss.ps.plan)->fdw_exprs,
                                   &node->ss.ps);

  node->fdw_state = state;
}

/**
 * Require each reader column to match its foreign table column by position,
 * name and type. A reader may return text for a jsonb column, because the scan
 * converts text input. Typmods must also agree, so PostgreSQL enforces them
 * and not the reader. Collation is not compared: values cross as text and the
 * foreign column collation applies locally.
 */
static void check_reader_columns(TupleDesc reader, TupleDesc table) {
  int position = 0;
  int attribute;

  for (attribute = 0; attribute < table->natts; attribute++) {
    Form_pg_attribute expected = TupleDescAttr(table, attribute);
    Form_pg_attribute actual;
    bool type_matches;

    if (expected->attisdropped)
      continue;

    actual = TupleDescAttr(reader, position);
    type_matches =
        actual->atttypid == expected->atttypid ||
        (actual->atttypid == TEXTOID && expected->atttypid == JSONBOID);

    if (strcmp(NameStr(actual->attname), NameStr(expected->attname)) != 0 ||
        !type_matches ||
        (actual->atttypmod != -1 && actual->atttypmod != expected->atttypmod))
      ereport(
          ERROR,
          (errcode(ERRCODE_DATATYPE_MISMATCH),
           errmsg("pg_data_proxy reader column %d \"%s\" does not match "
                  "foreign table column \"%s\"",
                  position + 1, NameStr(actual->attname),
                  NameStr(expected->attname)),
           errdetail(
               "The reader returns %s. The foreign table declares %s.",
               format_type_with_typemod(actual->atttypid, actual->atttypmod),
               format_type_with_typemod(expected->atttypid,
                                        expected->atttypmod))));

    position++;
  }
}

/** How one foreign column receives its value from the reader row. */
typedef enum ProxyColumnMode {
  PROXY_COLUMN_SKIP,
  PROXY_COLUMN_COPY,
  PROXY_COLUMN_TEXT
} ProxyColumnMode;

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
static void choose_column_modes(ProxyConversion *conversion) {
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

    if (actual->atttypid == expected->atttypid &&
        actual->atttypmod == expected->atttypmod &&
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
static HeapTuple scan_row(HeapTuple row, const ProxyConversion *conversion) {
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
      if (!isnull && TupleDescAttr(table, attribute)->attlen == -1)
        datums[attribute] = PointerGetDatum(PG_DETOAST_DATUM(value));
    } else if (isnull) {
      datums[attribute] = (Datum)0;
    } else {
      char *text = OutputFunctionCall(&outputs[attribute], value);

      datums[attribute] = InputFunctionCall(&input->attinfuncs[attribute], text,
                                            input->attioparams[attribute],
                                            input->atttypmods[attribute]);
    }
  }

  return heap_form_tuple(table, datums, nulls);
}

/** Convert SPI results into query-owned tuples; the tuplestore can spill. */
static void load_scan(ForeignScanState *node) {
  ProxyScan *state = node->fdw_state;
  TupleDesc descriptor = node->ss.ss_ScanTupleSlot->tts_tupleDescriptor;
  MemoryContext previous =
      MemoryContextSwitchTo(node->ss.ps.state->es_query_cxt);
  AttInMetadata *input = TupleDescGetAttInMetadata(descriptor);
  List *private = ((ForeignScan *)node->ss.ps.plan)->fdw_private;
  bool aggregated = list_length(private) > 2;
  List *metadata = aggregated ? lthird(private) : NIL;
  Oid table =
      aggregated
          ? DatumGetObjectId(
                ((Const *)list_nth(metadata, PROXY_AGG_TABLE))->constvalue)
          : RelationGetRelid(node->ss.ss_currentRelation);
  Oid function =
      aggregated ? aggregate_function(table_option(table, "aggregate_function"))
                 : executor_function(table_option(table, "read_function"));
  char *qualified = quote_qualified_identifier(
      get_namespace_name(get_func_namespace(function)),
      get_func_name(function));
  char *sql = psprintf("SELECT * FROM %s($1)", qualified);
  Oid argument_type = JSONBOID;
  Datum argument =
      JsonbPGetDatum(pg_data_proxy_scan_request(node, state->values));
  int columns = 0;
  int attribute;
  ProxyConversion conversion = {
      .table = descriptor,
      .input = input,
      .modes = palloc0_array(ProxyColumnMode, descriptor->natts),
      .outputs = palloc0_array(FmgrInfo, descriptor->natts),
      .datums = palloc0_array(Datum, descriptor->natts),
      .nulls = palloc0_array(bool, descriptor->natts)};
  MemoryContext row_context =
      AllocSetContextCreate(CurrentMemoryContext, "pg_data_proxy row", (Size)0,
                            (Size)8192, (Size)8192);

  for (attribute = 0; attribute < descriptor->natts; attribute++) {
    if (!TupleDescAttr(descriptor, attribute)->attisdropped)
      columns++;
  }

  state->rows = tuplestore_begin_heap(true, false, work_mem);
  if (SPI_connect() != SPI_OK_CONNECT)
    elog(ERROR, "pg_data_proxy SPI_connect failed");

  PG_TRY();
  {
    Portal cursor = SPI_cursor_open_with_args(NULL, sql, 1, &argument_type,
                                              &argument, NULL, true, 0);

    if (cursor == NULL || cursor->tupDesc == NULL)
      elog(ERROR, "pg_data_proxy executor did not return a SELECT result");

    if ((!aggregated && cursor->tupDesc->natts != columns) ||
        (aggregated &&
         (cursor->tupDesc->natts != 1 ||
          TupleDescAttr(cursor->tupDesc, 0)->atttypid != TEXTARRAYOID)))
      ereport(ERROR, (errcode(ERRCODE_DATATYPE_MISMATCH),
                      errmsg("pg_data_proxy executor column count does not "
                             "match the foreign table")));

    if (!aggregated) {
      check_reader_columns(cursor->tupDesc, descriptor);
      conversion.reader = cursor->tupDesc;
      choose_column_modes(&conversion);
    }

    /* SELECT portals keep nested DuckDB reads out of the outer EXPLAIN. */
    for (;;) {
      uint64 row;

      SPI_cursor_fetch(cursor, true, 1024);

      if (SPI_processed == 0) {
        SPI_freetuptable(SPI_tuptable);
        break;
      }

      for (row = 0; row < SPI_processed; row++) {
        char **values;
        HeapTuple tuple;
        bool isnull;
        Datum array_value;
        ArrayType *array;
        Datum *elements;
        bool *element_nulls;
        int count;

        CHECK_FOR_INTERRUPTS();

        if (!aggregated) {
          MemoryContext outer = MemoryContextSwitchTo(row_context);

          tuple = scan_row(SPI_tuptable->vals[row], &conversion);
          MemoryContextSwitchTo(outer);
          tuplestore_puttuple(state->rows, tuple);
          MemoryContextReset(row_context);
          continue;
        }

        values = palloc0_array(char *, descriptor->natts);
        array_value = SPI_getbinval(SPI_tuptable->vals[row],
                                    SPI_tuptable->tupdesc, 1, &isnull);

        if (isnull)
          ereport(ERROR, (errcode(ERRCODE_DATATYPE_MISMATCH),
                          errmsg("aggregate result array must not be NULL")));

        array = DatumGetArrayTypeP(array_value);
        deconstruct_array_builtin(array, TEXTOID, &elements, &element_nulls,
                                  &count);
        if (ARR_NDIM(array) != 1 || count != columns)
          ereport(ERROR,
                  (errcode(ERRCODE_DATATYPE_MISMATCH),
                   errmsg("aggregate result width does not match the plan")));

        for (attribute = 0; attribute < descriptor->natts; attribute++) {
          if (!element_nulls[attribute])
            values[attribute] = TextDatumGetCString(elements[attribute]);
        }
        pfree(elements);
        pfree(element_nulls);

        tuple = BuildTupleFromCStrings(input, values);
        tuplestore_puttuple(state->rows, tuple);
        heap_freetuple(tuple);

        for (attribute = 0; attribute < descriptor->natts; attribute++) {
          if (values[attribute] != NULL)
            pfree(values[attribute]);
        }

        pfree((void *)values);
      }

      SPI_freetuptable(SPI_tuptable);
    }

    SPI_cursor_close(cursor);
    SPI_finish();
    MemoryContextDelete(row_context);
  }
  PG_CATCH();
  {
    SPI_finish();
    MemoryContextDelete(row_context);
    tuplestore_end(state->rows);
    state->rows = NULL;

    MemoryContextSwitchTo(previous);
    PG_RE_THROW();
  }
  PG_END_TRY();

  tuplestore_rescan(state->rows);
  state->loaded = true;

  MemoryContextSwitchTo(previous);
}

/** Return one row, retaining spilled tuples in the query memory context. */
static TupleTableSlot *iterate_scan(ForeignScanState *node) {
  ProxyScan *state = node->fdw_state;
  TupleTableSlot *slot = node->ss.ss_ScanTupleSlot;
  MemoryContext previous;

  if (!state->loaded)
    load_scan(node);

  ExecClearTuple(slot);
  previous = MemoryContextSwitchTo(node->ss.ps.state->es_query_cxt);
  if (tuplestore_gettupleslot(state->rows, true, false, state->buffer))
    ExecCopySlot(slot, state->buffer);
  MemoryContextSwitchTo(previous);

  return slot;
}

/** Discard cached rows so rescans reapply the current execution context. */
static void rescan(ForeignScanState *node) {
  ProxyScan *state = node->fdw_state;

  ExecClearTuple(state->buffer);
  if (state->rows != NULL)
    tuplestore_end(state->rows);
  state->rows = NULL;
  state->loaded = false;
}

/** Release scan resources after successful or early termination. */
static void end_scan(ForeignScanState *node) {
  ProxyScan *state = node->fdw_state;

  if (state != NULL) {
    rescan(node);
    ExecDropSingleTupleTableSlot(state->buffer);
  }
}

/** Explain execution placement without exposing caller data or running SPI. */
static void explain_scan(ForeignScanState *node, struct ExplainState *explain) {
  List *private = ((ForeignScan *)node->ss.ps.plan)->fdw_private;
  int candidates = list_length(linitial(private));
  bool aggregated = list_length(private) > 2;

  ExplainPropertyText(
      "pg_data_proxy aggregation",
      aggregated ? "DuckDB; complete groups" : "PostgreSQL-local", explain);

  ExplainPropertyInteger("pg_data_proxy ordering keys", NULL,
                         list_length(lsecond(private)), explain);

  ExplainPropertyInteger("pg_data_proxy predicate candidates", NULL, candidates,
                         explain);
  ExplainPropertyText("pg_data_proxy execution", "private SPI executor",
                      explain);
  ExplainPropertyText("pg_data_proxy predicates",
                      aggregated ? "complete remote aggregate input"
                      : candidates == 0
                          ? "PostgreSQL-local"
                          : "candidate pushdown; PostgreSQL recheck",
                      explain);
}

/** Register the supported read-only PostgreSQL FDW callbacks. */
Datum pg_data_proxy_handler(PG_FUNCTION_ARGS) {
  FdwRoutine *routine = makeNode(FdwRoutine);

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

/** Accept only trusted executor bindings and finite public row estimates. */
Datum pg_data_proxy_validator(PG_FUNCTION_ARGS) {
  List *options = untransformRelOptions(PG_GETARG_DATUM(0));
  Oid context = PG_GETARG_OID(1);
  bool read_seen = false;
  bool rows_seen = false;
  bool ordering_seen = false;
  bool aggregate_seen = false;
  bool aggregation_seen = false;
  bool aggregation_enabled = false;
  ListCell *cell;

  foreach (cell, options) {
    DefElem *option = lfirst_node(DefElem, cell);
    double rows;

    if (context != ForeignTableRelationId ||
        (strcmp(option->defname, "read_function") != 0 &&
         strcmp(option->defname, "rows") != 0 &&
         strcmp(option->defname, "ordering") != 0 &&
         strcmp(option->defname, "aggregate_function") != 0 &&
         strcmp(option->defname, "aggregation") != 0))
      ereport(ERROR,
              (errcode(ERRCODE_FDW_INVALID_OPTION_NAME),
               errmsg("invalid pg_data_proxy option: %s", option->defname)));

    if (strcmp(option->defname, "read_function") == 0) {
      if (read_seen)
        ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                        errmsg("duplicate read_function option")));
      read_seen = true;
      executor_function(defGetString(option));
    } else if (strcmp(option->defname, "aggregate_function") == 0) {
      if (aggregate_seen)
        ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                        errmsg("duplicate aggregate_function option")));
      aggregate_function(defGetString(option));
      aggregate_seen = true;
    } else if (strcmp(option->defname, "aggregation") == 0) {
      if (aggregation_seen ||
          !parse_bool(defGetString(option), &aggregation_enabled))
        ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                        errmsg("invalid or duplicate aggregation option")));
      aggregation_seen = true;
    } else if (strcmp(option->defname, "ordering") == 0) {
      bool enabled;

      if (ordering_seen || !parse_bool(defGetString(option), &enabled))
        ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                        errmsg("invalid or duplicate ordering option")));

      ordering_seen = true;
    } else {
      if (rows_seen || !pg_data_proxy_parse_rows(defGetString(option), &rows))
        ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                        errmsg("invalid or duplicate public row estimate")));
      rows_seen = true;
    }
  }
  if (context == ForeignTableRelationId && !read_seen)
    ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                    errmsg("read_function is required")));
  if (aggregation_enabled && !aggregate_seen)
    ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE),
                    errmsg("aggregation requires aggregate_function")));
  PG_RETURN_VOID();
}
