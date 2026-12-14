#include "postgres.h"
#include "pg_data_proxy.h"
#include "access/transam.h"
#include "catalog/pg_type_d.h"
#include "executor/executor.h"
#include "miscadmin.h"
#include "nodes/makefuncs.h"
#include "nodes/nodeFuncs.h"
#include "optimizer/clauses.h"
#include "optimizer/optimizer.h"
#include "optimizer/restrictinfo.h"
#include "utils/array.h"
#include "utils/builtins.h"
#include "utils/fmgroids.h"
#include "utils/lsyscache.h"
#include "mb/pg_wchar.h"
#include "utils/fmgrprotos.h"
#include "utils/guc.h"
#include "utils/numeric.h"
#include "utils/pg_locale.h"
#include "utils/uuid.h"
#include "utils/date.h"
#include "utils/datetime.h"
#include "utils/timestamp.h"
#include "utils/typcache.h"
#include "access/stratnum.h"
#include "datatype/timestamp.h"
#include "common/int.h"
#include "catalog/pg_am_d.h"
#include "commands/defrem.h"
#include "catalog/pg_aggregate.h"
#include "optimizer/pathnode.h"
#include "optimizer/tlist.h"

/** The most digits of a numeric value that the protocol carries. DuckDB then compares it exactly with a decimal column
 * of 18 digits, because the common type needs at most 36 digits. A numeric typmod holds the precision above 16 bits. */
enum { PROXY_NUMERIC_DIGITS = 18, NUMERIC_PRECISION_SHIFT = 16 };

/** Translate PostgreSQL scalar identifiers at the backend boundary. */
ProxyType pg_data_proxy_wire_type(Oid type)
{
    switch (type) {
    case INT2OID:
        return PROXY_INT2;
    case INT4OID:
        return PROXY_INT4;
    case INT8OID:
        return PROXY_INT8;
    case BOOLOID:
        return PROXY_BOOL;
    case UUIDOID:
        return PROXY_UUID;
    case DATEOID:
        return PROXY_DATE;
    case TIMESTAMPOID:
        return PROXY_TIMESTAMP;
    case TIMESTAMPTZOID:
        return PROXY_TIMESTAMPTZ;
    case TEXTOID:
        return PROXY_TEXT;
    case NUMERICOID:
        return PROXY_NUMERIC;
    default:
        return PROXY_UNSUPPORTED;
    }
}

/** Report whether a column may appear in a pushed predicate or ordering. Text needs a UTF-8 database, because DuckDB
 * reads the bytes as UTF-8. A numeric column needs a declared precision of 18 digits or less. */
bool pg_data_proxy_column_type(const Var *column)
{
    const ProxyType wire = pg_data_proxy_wire_type(column->vartype);

    if (wire == PROXY_TEXT) {
        return GetDatabaseEncoding() == PG_UTF8;
    }

    if (wire == PROXY_NUMERIC) {
        return column->vartypmod >= (int32)VARHDRSZ &&
               ((column->vartypmod - (int32)VARHDRSZ) >> NUMERIC_PRECISION_SHIFT) <= PROXY_NUMERIC_DIGITS;
    }

    return wire == PROXY_INT8 || wire == PROXY_BOOL || wire == PROXY_UUID || wire == PROXY_DATE ||
           wire == PROXY_TIMESTAMP || wire == PROXY_TIMESTAMPTZ;
}

/** Report whether DuckDB compares a text value under this collation exactly as PostgreSQL does. DuckDB compares bytes.
 * Equality agrees under every deterministic collation. An ordering agrees only under a byte collation such as C. */
bool pg_data_proxy_collation_exact(Oid collation, bool ordered)
{
    const struct pg_locale_struct *locale;

    if (!OidIsValid(collation)) {
        return true;
    }

    locale = pg_newlocale_from_collation(collation);

    return locale->deterministic && (!ordered || locale->collate_is_c);
}

/** Store a column type in planner metadata as the integer of its wire type. */
Integer *pg_data_proxy_type_node(Oid type)
{
    const ProxyType wire = pg_data_proxy_wire_type(type);

    return makeInteger((int)wire);
}

/** The years that the reader accepts: four digits, so 1 to 9999 AD. PostgreSQL also stores BC years, which decode to a
 * year of zero or less, and years above 9999. */
enum { PROXY_FIRST_YEAR = 1, PROXY_LAST_YEAR = 9999 };

/** A date or timestamp value and its wire type. */
typedef struct TemporalValue {
    ProxyType type;
    Datum datum;
} TemporalValue;

/** Decode a date or a timestamp into calendar fields. Return false for an infinity, for a year that the reader cannot
 * read, and for a value that PostgreSQL cannot decode. The session zone and DateStyle play no role: a timestamptz
 * decodes in UTC. */
static bool temporal_fields(const TemporalValue *value, struct pg_tm *tm, fsec_t *fsec)
{
    const Datum datum = value->datum;

    if (value->type == PROXY_DATE) {
        if (DATE_NOT_FINITE(DatumGetDateADT(datum))) {
            return false;
        }

        j2date(DatumGetDateADT(datum) + POSTGRES_EPOCH_JDATE, &tm->tm_year, &tm->tm_mon, &tm->tm_mday);
        *fsec = 0;
    } else if (TIMESTAMP_NOT_FINITE(DatumGetTimestamp(datum)) ||
               timestamp2tm(DatumGetTimestamp(datum), NULL, tm, fsec, NULL, NULL) != 0) {
        return false;
    }

    return tm->tm_year >= PROXY_FIRST_YEAR && tm->tm_year <= PROXY_LAST_YEAR;
}

/** Run an output function with the transmission modes of postgres_fdw: DateStyle ISO and TimeZone UTC. The text of a
 * date or a timestamp then depends on neither the session nor the database. */
const char *pg_data_proxy_temporal_output(Oid output, Datum datum)
{
    const int nest = NewGUCNestLevel();
    const char *printed;

    set_config_option("DateStyle", "ISO", PGC_USERSET, PGC_S_SESSION, GUC_ACTION_SAVE, true, 0, false);
    set_config_option("TimeZone", "UTC", PGC_USERSET, PGC_S_SESSION, GUC_ACTION_SAVE, true, 0, false);
    printed = OidOutputFunctionCall(output, datum);
    AtEOXact_GUC(false, nest);

    return printed;
}

/** Count the digits of a numeric text. */
static int digit_count(const char *printed)
{
    int digits = 0;

    for (const char *cursor = printed; *cursor != '\0'; cursor++) {
        digits += (*cursor >= '0' && *cursor <= '9') ? 1 : 0;
    }

    return digits;
}

/** A value and its PostgreSQL type. */
typedef struct Typed {
    Oid type;
    Datum datum;
} Typed;

/** Return the output text of a value, or NULL when the protocol cannot carry it: a text of 256 bytes or more, a numeric
 * with a NaN, an infinity or more than 18 digits, or a date or timestamp with an infinity or a year outside 1 to 9999.
 * The text is the one that the type prints, so PostgreSQL decides its form. */
static const char *wire_text(const Typed *value)
{
    const Oid type = value->type;
    const Datum datum = value->datum;
    const ProxyType wire = pg_data_proxy_wire_type(type);
    const bool temporal = wire == PROXY_DATE || wire == PROXY_TIMESTAMP || wire == PROXY_TIMESTAMPTZ;
    struct pg_tm tm;
    fsec_t fsec;
    Oid output;
    bool varlena;
    const char *printed;

    if ((temporal && !temporal_fields(&(TemporalValue){.type = wire, .datum = datum}, &tm, &fsec)) ||
        (wire == PROXY_NUMERIC && (numeric_is_nan(DatumGetNumeric(datum)) || numeric_is_inf(DatumGetNumeric(datum))))) {
        return NULL;
    }

    getTypeOutputInfo(type, &output, &varlena);
    printed = temporal ? pg_data_proxy_temporal_output(output, datum) : OidOutputFunctionCall(output, datum);

    if ((wire == PROXY_TEXT && strlen(printed) >= PROXY_TEXT_CAPACITY) ||
        (wire == PROXY_NUMERIC && digit_count(printed) > PROXY_NUMERIC_DIGITS)) {
        return NULL;
    }

    return printed;
}

/** Report whether the protocol carries a value of this type. A type that it does not carry never fails here, because
 * the comparison check rejects it. */
static bool value_fits(Oid type, Datum datum)
{
    const ProxyType wire = pg_data_proxy_wire_type(type);

    return wire == PROXY_UNSUPPORTED || wire == PROXY_BOOL || wire_text(&(Typed){.type = type, .datum = datum}) != NULL;
}

/** Report whether a constant, or every member of a constant array, fits the protocol. */
bool pg_data_proxy_const_fits(const Const *constant)
{
    const Oid element = get_element_type(constant->consttype);
    ArrayIterator iterator;
    Datum item;
    bool item_null;
    bool fits = true;

    if (constant->constisnull) {
        return true;
    }

    if (!OidIsValid(element)) {
        return value_fits(constant->consttype, constant->constvalue);
    }

    iterator = array_create_iterator(DatumGetArrayTypeP(constant->constvalue), 0, NULL);
    while (fits && array_iterate(iterator, &item, &item_null)) {
        fits = item_null || value_fits(element, item);
    }

    array_free_iterator(iterator);
    return fits;
}

/** Raise the error for a value that the protocol cannot carry. */
static pg_noreturn void unpushable(ProxyType type)
{
    if (type == PROXY_DATE || type == PROXY_TIMESTAMP || type == PROXY_TIMESTAMPTZ) {
        ereport(ERROR, (errcode(ERRCODE_DATETIME_VALUE_OUT_OF_RANGE),
                        errmsg("an infinite date or timestamp, or a year outside 1 to 9999, cannot be pushed to the "
                               "reader")));
    }

    ereport(ERROR, (errcode(ERRCODE_STRING_DATA_RIGHT_TRUNCATION),
                    errmsg("a text or numeric value cannot be pushed to the reader"),
                    errdetail("A text value holds at most %d bytes. A numeric value holds at most %d digits, "
                              "and no NaN or infinity.",
                              PROXY_TEXT_CAPACITY - 1, PROXY_NUMERIC_DIGITS)));
}

/** Turn one backend scalar or array element into a JSON value: null, a boolean, or the output text of its type. */
static JsonbValue wire_value(const ExprState *expression, Datum datum, bool isnull)
{
    Oid type = exprType((Node *)expression->expr);
    const Oid element = get_element_type(type);
    ProxyType wire;
    const char *printed;

    if (isnull) {
        return (JsonbValue){.type = jbvNull};
    }

    type = OidIsValid(element) ? element : type;
    wire = pg_data_proxy_wire_type(type);

    if (wire == PROXY_UNSUPPORTED) {
        elog(ERROR, "unsupported pg_data_proxy value type");
    }

    if (wire == PROXY_BOOL) {
        return (JsonbValue){.type = jbvBool, .val.boolean = DatumGetBool(datum)};
    }

    printed = wire_text(&(Typed){.type = type, .datum = datum});
    if (printed == NULL) {
        unpushable(wire);
    }

    return (JsonbValue){.type = jbvString, .val.string = {.len = (int)strlen(printed), .val = pstrdup(printed)}};
}

/** The planned predicates of a scan and the expressions that give their values. */
typedef struct PlannedPredicates {
    const List *predicates;
    const List *values;
} PlannedPredicates;

/** Push the elements of a bound array. A NULL array is a null value, and the elements keep their NULL members. */
static void push_array(JsonbParseState **state, const ExprState *expression, Datum datum, bool isnull)
{
    ArrayIterator iterator;
    Datum element;
    bool element_null;

    if (isnull) {
        pg_data_proxy_null_array_value(state);
        return;
    }

    iterator = array_create_iterator(DatumGetArrayTypeP(datum), 0, NULL);
    pg_data_proxy_begin_array_value(state);

    while (array_iterate(iterator, &element, &element_null)) {
        const JsonbValue value = wire_value(expression, element, element_null);

        CHECK_FOR_INTERRUPTS();
        pg_data_proxy_push_element(state, &value);
    }

    pg_data_proxy_end_array_value(state);
    array_free_iterator(iterator);
}

/** Evaluate the value of one planned comparison and push it. The NULL tests have none. */
static void push_value(JsonbParseState **state, ForeignScanState *node, ExprState *expression, ProxyOperator operation)
{
    bool isnull;
    Datum datum;

    if (operation == PROXY_IS_NULL || operation == PROXY_IS_NOT_NULL) {
        return;
    }

    datum = ExecEvalExprSwitchContext(expression, node->ss.ps.ps_ExprContext, &isnull);

    if (operation == PROXY_EQ_ANY || operation == PROXY_NEQ_ALL) {
        push_array(state, expression, datum, isnull);
    } else {
        const JsonbValue value = wire_value(expression, datum, isnull);

        pg_data_proxy_push_value(state, &value);
    }
}

/** Push one planned node and its children. A leaf takes the next value of the walk. */
static void push_node(JsonbParseState **state, ForeignScanState *node, const List *metadata, int *cursor,
                      const List *values)
{
    const ListCell *child;

    if (IsA(linitial(metadata), Integer)) {
        pg_data_proxy_begin_tree(state, (ProxyCombine)intVal(linitial(metadata)));

        for_each_from(child, metadata, 1)
        {
            push_node(state, node, lfirst(child), cursor, values);
        }

        pg_data_proxy_end_tree(state);
        return;
    }

    {
        const ProxyColumn column = {.name = strVal(linitial(metadata)), .type = (ProxyType)intVal(lthird(metadata))};
        const ProxyOperator operation = (ProxyOperator)intVal(lsecond(metadata));

        pg_data_proxy_begin_comparison(state, column, operation);
        push_value(state, node, list_nth(values, (*cursor)++), operation);
        pg_data_proxy_end_comparison(state);
    }
}

/** Push the predicates of a request, when there are any. The values are those of the caller. */
static void push_predicates(JsonbParseState **state, ForeignScanState *node, const PlannedPredicates *planned)
{
    int cursor = 0;

    if (planned->predicates == NIL) {
        return;
    }

    pg_data_proxy_begin_list(state, "predicates");

    foreach_ptr(const List, predicate, planned->predicates)
    {
        push_node(state, node, predicate, &cursor, planned->values);
    }

    pg_data_proxy_end_list(state);
    Assert(cursor == list_length(planned->values));
}

/** Push the ordering keys of a scan request, when there are any. */
static void push_ordering(JsonbParseState **state, const List *ordering)
{
    if (ordering == NIL) {
        return;
    }

    pg_data_proxy_begin_list(state, "order_by");

    foreach_ptr(const List, metadata, ordering)
    {
        pg_data_proxy_push_order(state, (ProxyColumn){strVal(linitial(metadata)), (ProxyType)intVal(lsecond(metadata))},
                                 intVal(lthird(metadata)) != 0, intVal(lfourth(metadata)) != 0);
    }

    pg_data_proxy_end_list(state);
}

/** Push the grouping keys and the aggregates of an aggregate request. The group list is present and may be empty. */
static void push_aggregates(JsonbParseState **state, const List *aggregate)
{
    const List *group_metadata = list_nth(aggregate, PROXY_AGG_GROUPS);
    const List *item_metadata = list_nth(aggregate, PROXY_AGG_ITEMS);

    pg_data_proxy_begin_list(state, "group_by");

    foreach_ptr(const List, metadata, group_metadata)
    {
        pg_data_proxy_push_group(state,
                                 (ProxyColumn){strVal(linitial(metadata)), (ProxyType)intVal(lsecond(metadata))});
    }

    pg_data_proxy_end_list(state);
    pg_data_proxy_begin_list(state, "aggregates");

    foreach_ptr(const List, metadata, item_metadata)
    {
        const char *column = strVal(lsecond(metadata));

        pg_data_proxy_push_aggregate(
            state, (ProxyAggregateKind)intVal(linitial(metadata)),
            (ProxyColumn){*column == '\0' ? NULL : column, (ProxyType)intVal(lthird(metadata))});
    }

    pg_data_proxy_end_list(state);
}

/** Build the request of one scan from the plan and the current values of its caller, in one pass over the plan. */
Jsonb *pg_data_proxy_scan_request(ForeignScanState *node, const List *values)
{
    const List *private = ((ForeignScan *)node->ss.ps.plan)->fdw_private;
    const List *aggregate = list_nth(private, PROXY_PLAN_AGGREGATE);
    const List *fetch = list_nth(private, PROXY_PLAN_LIMIT);
    JsonbParseState *state = NULL;

    CHECK_FOR_INTERRUPTS();
    pg_data_proxy_open(&state, aggregate != NIL ? "aggregate" : "scan");
    push_predicates(&state, node, &(PlannedPredicates){list_nth(private, PROXY_PLAN_PREDICATES), values});

    if (aggregate != NIL) {
        push_aggregates(&state, aggregate);
    } else {
        push_ordering(&state, list_nth(private, PROXY_PLAN_ORDERING));
    }

    if (fetch != NIL) {
        pg_data_proxy_push_limit(&state, pg_strtoint64(strVal(linitial(fetch))));
    }

    return pg_data_proxy_close(&state);
}
