#include "postgres.h"
#include "pg_data_proxy_duckdb.h"
#include "catalog/pg_type_d.h"
#include "executor/executor.h"
#include "fmgr.h"
#include "funcapi.h"
#include "miscadmin.h"
#include "parser/parse_coerce.h"
#include "utils/builtins.h"
#include "utils/fmgrprotos.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"

pg_noreturn void duckdb_wrong_shape(const char *message)
{
    ereport(ERROR, (errcode(ERRCODE_DATATYPE_MISMATCH), errmsg("%s", message)));
}

/** Source types come from the published column options, not from DuckDB's text serialization. */
static const char *backend_column_type(Jsonb *request, int index)
{
    JsonbValue columns;
    JsonbValue type;
    const JsonbValue *column;

    if (pg_data_proxy_json_get(&request->root, "columns", &columns) == NULL || columns.type != jbvBinary ||
        !JsonContainerIsArray(columns.val.binary.data)) {
        pg_data_proxy_invalid_parameter("backend columns must be an array");
    }

    column = getIthJsonbValueFromContainer(columns.val.binary.data, (uint32)index);

    if (column == NULL || column->type != jbvBinary || !JsonContainerIsObject(column->val.binary.data) ||
        pg_data_proxy_json_get(column->val.binary.data, "type", &type) == NULL || type.type != jbvString) {
        pg_data_proxy_invalid_parameter("backend column requires a source type");
    }

    return pnstrdup(type.val.string.val, (size_t)type.val.string.len);
}

/** Widen a FLOAT before text output, so its short FLOAT representation does not change the DOUBLE value. */
static const char *backend_column_cast(const char *source, Oid target)
{
    if (target == JSONBOID) {
        return "::json";
    }
    if (target == FLOAT8OID && (pg_strcasecmp(source, "FLOAT") == 0 || pg_strcasecmp(source, "REAL") == 0 ||
                                pg_strcasecmp(source, "FLOAT4") == 0)) {
        return "::double precision";
    }
    return "";
}

/** DuckDB emits exact sum/count carriers for AVG; PostgreSQL owns numeric division and its result scale. */
static bool backend_average(Jsonb *request, const char *name)
{
    JsonbValue aggregate;
    JsonbValue measures;

    if (pg_data_proxy_json_get(&request->root, "aggregate", &aggregate) == NULL) {
        return false;
    }

    if (aggregate.type != jbvBinary || !JsonContainerIsObject(aggregate.val.binary.data) ||
        pg_data_proxy_json_get(aggregate.val.binary.data, "measures", &measures) == NULL ||
        measures.type != jbvBinary || !JsonContainerIsArray(measures.val.binary.data)) {
        pg_data_proxy_invalid_parameter("invalid aggregate measures");
    }

    for (uint32 index = 0; index < JsonContainerSize(measures.val.binary.data); index++) {
        const JsonbValue *measure = getIthJsonbValueFromContainer(measures.val.binary.data, index);
        JsonbValue function;
        JsonbValue output;

        if (measure->type != jbvBinary || !JsonContainerIsObject(measure->val.binary.data) ||
            pg_data_proxy_json_get(measure->val.binary.data, "function", &function) == NULL ||
            pg_data_proxy_json_get(measure->val.binary.data, "output", &output) == NULL || function.type != jbvString ||
            output.type != jbvString) {
            pg_data_proxy_invalid_parameter("invalid aggregate measure");
        }

        if (function.val.string.len == (int)strlen("avg") &&
            memcmp(function.val.string.val, "avg", strlen("avg")) == 0 && output.val.string.len == (int)strlen(name) &&
            memcmp(output.val.string.val, name, strlen(name)) == 0) {
            return true;
        }
    }
    return false;
}

typedef struct DuckdbColumn {
    int attribute;
    bool native;
    bool average;
    bool truncate;
    FmgrInfo coercion;
    PGFunction scale;
} DuckdbColumn;

typedef struct DuckdbType {
    PGFunction scale;
    Oid type;
    bool integer;
} DuckdbType;

static const DuckdbType native_types[] = {{NULL, INT8OID, true},
                                          {NULL, INT4OID, true},
                                          {NULL, INT2OID, true},
                                          {NULL, BOOLOID, false},
                                          {NULL, UUIDOID, false},
                                          {NULL, DATEOID, false},
                                          {timestamp_scale, TIMESTAMPOID, false},
                                          {timestamptz_scale, TIMESTAMPTZOID, false},
                                          {NULL, TEXTOID, false},
                                          {NULL, FLOAT8OID, false},
                                          {NULL, FLOAT4OID, false},
                                          {numeric, NUMERICOID, false},
                                          {time_scale, TIMEOID, false},
                                          {timetz_scale, TIMETZOID, false},
                                          {interval_scale, INTERVALOID, false},
                                          {NULL, BYTEAOID, false}};

static const DuckdbType *backend_native_type(Oid type)
{
    for (size_t index = 0; index < lengthof(native_types); index++) {
        if (native_types[index].type == type) {
            return &native_types[index];
        }
    }
    return NULL;
}

static bool backend_native_column(const FormData_pg_attribute *column)
{
    const Oid element = get_element_type(column->atttypid);

    return backend_native_type(column->atttypid) != NULL ||
           (column->atttypmod < 0 && OidIsValid(element) && backend_native_type(element) != NULL);
}

static bool backend_integer(Oid type)
{
    const DuckdbType *entry = backend_native_type(type);

    return entry != NULL && entry->integer;
}

static bool backend_coercion(Oid source, const FormData_pg_attribute *target, DuckdbColumn *column)
{
    Oid function;
    const bool integer = backend_integer(source);
    const bool truncate = source == NUMERICOID && backend_integer(target->atttypid);
    const bool permitted = truncate ||
                           (integer && (backend_integer(target->atttypid) || target->atttypid == NUMERICOID)) ||
                           (source == FLOAT4OID && target->atttypid == FLOAT8OID);

    column->coercion.fn_oid = InvalidOid;
    column->truncate = truncate;
    if (source == target->atttypid) {
        return true;
    }
    if (!permitted ||
        find_coercion_pathway(target->atttypid, source, COERCION_EXPLICIT, &function) != COERCION_PATH_FUNC ||
        !OidIsValid(function) || get_func_nargs(function) != 1) {
        return false;
    }
    fmgr_info(function, &column->coercion);
    return true;
}

static bool backend_row_shape(const PgDataProxyBackendScan *call, DuckdbColumn *columns, TupleDesc actual)
{
    const int count = call->descriptor->natts;
    const DuckdbColumn *last;
    bool fallback = false;

    if (count == 0) {
        duckdb_wrong_shape("backend result requires at least one column");
    }
    last = &columns[count - 1];

    if (actual->natts != last->attribute + (last->average ? 1 : 0)) {
        duckdb_wrong_shape("duckdb returned the wrong number of columns");
    }
    for (int index = 0; index < count; index++) {
        DuckdbColumn *column = &columns[index];
        const Oid source = TupleDescAttr(actual, column->attribute - 1)->atttypid;
        const FormData_pg_attribute *target = TupleDescAttr(call->descriptor, index);

        if (column->average) {
            if (source != NUMERICOID || TupleDescAttr(actual, column->attribute)->atttypid != INT8OID) {
                duckdb_wrong_shape("duckdb returned the wrong average carriers");
            }
        } else if (column->native) {
            if (!backend_coercion(source, target, column)) {
                column->native = false;
                fallback = true;
            }
        } else if (source != TEXTOID) {
            duckdb_wrong_shape("duckdb returned the wrong text carrier");
        }
    }
    return fallback;
}

static Datum backend_row_value(const Datum *source_values, const bool *source_nulls, DuckdbColumn *column,
                               const FormData_pg_attribute *target, AttInMetadata *input, int position, bool *isnull)
{
    const Datum value = source_values[column->attribute - 1];

    *isnull = source_nulls[column->attribute - 1];

    if (*isnull) {
        return (Datum)0;
    }
    if (column->average) {
        const bool count_null = source_nulls[column->attribute];
        const Datum count = source_values[column->attribute];

        if (count_null || DatumGetInt64(count) <= 0) {
            duckdb_wrong_shape("invalid average count");
        }
        return DirectFunctionCall2(numeric_div, value, DirectFunctionCall1(int8_numeric, count));
    }
    if (column->native) {
        Datum converted = value;

        if (column->truncate) {
            converted = DirectFunctionCall2(numeric_trunc, converted, Int32GetDatum(0));
        }
        if (OidIsValid(column->coercion.fn_oid)) {
            converted = FunctionCall1(&column->coercion, converted);
        }
        if (column->scale != NULL && target->atttypmod >= 0) {
            converted = DirectFunctionCall2(column->scale, converted, Int32GetDatum(target->atttypmod));
        }
        return converted;
    }
    return InputFunctionCall(&input->attinfuncs[position], TextDatumGetCString(value), input->attioparams[position],
                             input->atttypmods[position]);
}

typedef struct DuckdbReceiver {
    DestReceiver receiver;
    const PgDataProxyBackendScan *call;
    Tuplestorestate *rows;
    DuckdbTransport *transport;
} DuckdbReceiver;

struct DuckdbTransport {
    DuckdbColumn *columns;
    AttInMetadata *input;
    Datum *values;
    bool *nulls;
    DuckdbReceiver receiver;
    MemoryContext row_context;
};

static void receiver_start(DestReceiver *self, int operation, TupleDesc descriptor)
{
    (void)self;
    (void)operation;
    (void)descriptor;
}
static void receiver_end(DestReceiver *self)
{
    (void)self;
}
static bool receiver_row(TupleTableSlot *slot, DestReceiver *destination)
{
    DuckdbReceiver *receiver = (DuckdbReceiver *)destination;
    DuckdbTransport *state = receiver->transport;
    MemoryContext previous;
    slot_getallattrs(slot);
    previous = MemoryContextSwitchTo(state->row_context);
    CHECK_FOR_INTERRUPTS();
    for (int i = 0; i < receiver->call->descriptor->natts; i++) {
        state->values[i] =
            backend_row_value(slot->tts_values, slot->tts_isnull, &state->columns[i],
                              TupleDescAttr(receiver->call->descriptor, i), state->input, i, &state->nulls[i]);
    }
    tuplestore_putvalues(receiver->rows, receiver->call->descriptor, state->values, state->nulls);
    MemoryContextSwitchTo(previous);
    MemoryContextReset(state->row_context);
    return true;
}
static void backend_projection(StringInfo sql, Jsonb *request, const FormData_pg_attribute *column, int index,
                               DuckdbColumn *transport)
{
    const char *name = NameStr(column->attname);

    if (transport->average) {
        appendStringInfo(sql, "%sr[%s] AS %s, r[%s]::bigint AS %s", index == 0 ? "" : ", ",
                         quote_literal_cstr(psprintf("%s_sum", name)), quote_identifier(name),
                         quote_literal_cstr(psprintf("%s_count", name)), quote_identifier(psprintf("%s_count", name)));
    } else {
        const char *source = backend_column_type(request, index);
        appendStringInfo(sql, "%sr[%s]%s%s AS %s", index == 0 ? "" : ", ", quote_literal_cstr(name),
                         transport->native ? "" : backend_column_cast(source, column->atttypid),
                         transport->native && column->atttypid != TEXTOID ? "" : "::text", quote_identifier(name));
    }
}

static void backend_query(StringInfo sql, const PgDataProxyBackendScan *call, Jsonb *request, const char *composed,
                          DuckdbColumn *columns)
{
    int attribute = 1;

    resetStringInfo(sql);
    appendStringInfoString(sql, "SELECT ");
    for (int index = 0; index < call->descriptor->natts; index++) {
        const FormData_pg_attribute *column = TupleDescAttr(call->descriptor, index);

        if (column->attisdropped) {
            duckdb_wrong_shape("backend result descriptor contains a dropped column");
        }
        columns[index].attribute = attribute;
        backend_projection(sql, request, column, index, &columns[index]);
        attribute += columns[index].average ? 2 : 1;
    }
    /* pg_duckdb infers its row type from a literal query at plan time, not a bound parameter. */
    appendStringInfo(sql, " FROM duckdb.query(%s) r", quote_literal_cstr(composed));
}

DuckdbTransport *duckdb_transport_create(const PgDataProxyBackendScan *scan)
{
    DuckdbTransport *state = palloc0(sizeof(*state));

    state->columns = palloc0_array(DuckdbColumn, (Size)scan->descriptor->natts);
    state->input = TupleDescGetAttInMetadata(scan->descriptor);
    state->values = palloc_array(Datum, (Size)scan->descriptor->natts);
    state->nulls = palloc_array(bool, (Size)scan->descriptor->natts);
    state->row_context = AllocSetContextCreate(CurrentMemoryContext, "pg_data_proxy conversion", ALLOCSET_SMALL_SIZES);
    state->receiver = (DuckdbReceiver){.receiver = {.receiveSlot = receiver_row,
                                                    .rStartup = receiver_start,
                                                    .rShutdown = receiver_end,
                                                    .rDestroy = receiver_end,
                                                    .mydest = DestTuplestore},
                                       .call = scan,
                                       .transport = state};
    for (int index = 0; index < scan->descriptor->natts; index++) {
        const FormData_pg_attribute *column = TupleDescAttr(scan->descriptor, index);
        const DuckdbType *type = backend_native_type(column->atttypid);

        state->columns[index].native = backend_native_column(column);
        state->columns[index].average = backend_average(scan->request, NameStr(column->attname));
        state->columns[index].scale = type == NULL ? NULL : type->scale;
    }
    return state;
}

void duckdb_transport_query(StringInfo sql, const PgDataProxyBackendScan *scan, const char *composed,
                            DuckdbTransport *transport)
{
    backend_query(sql, scan, scan->request, composed, transport->columns);
}

bool duckdb_transport_shape(const PgDataProxyBackendScan *scan, DuckdbTransport *transport, TupleDesc actual)
{
    return backend_row_shape(scan, transport->columns, actual);
}

DestReceiver *duckdb_transport_receiver(DuckdbTransport *transport, Tuplestorestate *rows)
{
    transport->receiver.rows = rows;
    return &transport->receiver.receiver;
}

void duckdb_transport_close(DuckdbTransport *transport)
{
    MemoryContextDelete(transport->row_context);
}
