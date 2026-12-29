#include "postgres.h"
#include "pg_data_proxy_duckdb.h"
#include "fmgr.h"
#include "catalog/pg_type_d.h"
#include "lib/stringinfo.h"
#include "utils/builtins.h"
#include "utils/fmgrprotos.h"
#include "utils/guc.h"
#include "utils/jsonb.h"
#include "utils/lsyscache.h"
#include "utils/numeric.h"

PG_FUNCTION_INFO_V1(pg_data_proxy_interval_filter);

/** Render temporal policy values in ISO form and UTC, independently of caller settings. */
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

/** Limits of the exact comparison. DuckDB holds at most 38 digits in a DECIMAL, so both sides of a comparison must fit
 * them. The integer types hold the digits of their widest value. */
enum IntervalLimits {
    INTERVAL_DECIMAL_DIGITS = 38,
    INTERVAL_UBIGINT_DIGITS = 20,
    INTERVAL_BIGINT_DIGITS = 19,
    INTERVAL_INT_DIGITS = 10,
    INTERVAL_NO_TYPMOD = -1,
    INTERVAL_COLUMN_SLOTS = 5,
    INTERVAL_DECIMAL_WORDS = 2,
    INTERVAL_INTEGER_TYPES = 9,
    INTERVAL_FLOAT_TYPES = 3,
    INTERVAL_TEMPORAL_KINDS = 3
};

/** An interval grant as the database stores it. A missing bound is NULL. */
typedef struct IntervalGrant {
    const char *kind;
    const char *lower;
    const char *upper;
    bool lower_inclusive;
    bool upper_inclusive;
} IntervalGrant;

/** The DuckDB column that an interval compares, and its declared type. */
typedef struct IntervalColumn {
    const char *name;
    const char *type;
} IntervalColumn;

/** What a comparison needs: the SQL of the column and of each bound. A missing bound has no SQL. */
typedef struct IntervalOperand {
    const char *column;
    const char *lower;
    const char *upper;
} IntervalOperand;

/** A numeric bound in its shortest form, and the digits that an exact comparison must hold for it. */
typedef struct NumberBound {
    const char *text;
    int fraction;
    int integer;
} NumberBound;

/** The integer digits and the scale that a DuckDB number type declares. A float compares as a float. */
typedef struct ColumnShape {
    bool exact;
    int digits;
    int scale;
} ColumnShape;

typedef struct IntegerType {
    const char *name;
    int digits;
} IntegerType;

/** A kind of temporal interval, its DuckDB type, its PostgreSQL type and the column types that can hold it. */
typedef struct TemporalKind {
    const char *name;
    const char *duckdb;
    Oid type;
    const char *columns[INTERVAL_COLUMN_SLOTS];
} TemporalKind;

static const IntegerType integer_types[INTERVAL_INTEGER_TYPES] = {
    {"BIGINT", INTERVAL_BIGINT_DIGITS}, {"UBIGINT", INTERVAL_UBIGINT_DIGITS}, {"TINYINT", INTERVAL_INT_DIGITS},
    {"SMALLINT", INTERVAL_INT_DIGITS},  {"INTEGER", INTERVAL_INT_DIGITS},     {"INT", INTERVAL_INT_DIGITS},
    {"UTINYINT", INTERVAL_INT_DIGITS},  {"USMALLINT", INTERVAL_INT_DIGITS},   {"UINTEGER", INTERVAL_INT_DIGITS},
};

static const char *const float_types[INTERVAL_FLOAT_TYPES] = {"FLOAT", "REAL", "DOUBLE"};

static const TemporalKind temporal_kinds[INTERVAL_TEMPORAL_KINDS] = {
    {"date", "DATE", DATEOID, {"DATE", NULL}},
    {"timestamp", "TIMESTAMP", TIMESTAMPOID, {"TIMESTAMP", "TIMESTAMP_S", "TIMESTAMP_MS", "TIMESTAMP_NS", NULL}},
    {"timestamptz", "TIMESTAMPTZ", TIMESTAMPTZOID, {"TIMESTAMPTZ", "TIMESTAMP WITH TIME ZONE", NULL}},
};

/** Raise the error for an interval that the column cannot hold exactly. */
static pg_noreturn void interval_mismatch(const char *detail)
{
    ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE), errmsg("an interval grant does not fit the column"),
                    errdetail("%s", detail)));
}

/** Read one string member of an interval object. Return NULL when the member is missing or null. */
static const char *interval_member(Jsonb *interval, const char *key)
{
    JsonbValue found;

    if (getKeyJsonValueFromContainer(&interval->root, key, (int)strlen(key), &found) == NULL || found.type == jbvNull) {
        return NULL;
    }

    if (found.type != jbvString) {
        interval_mismatch("An interval member is not a string.");
    }

    return pnstrdup(found.val.string.val, (size_t)found.val.string.len);
}

/** Decode the stored interval. The database checked it when the grant was written, so a bad shape here is an error of
 * the caller and not an input error. */
static IntervalGrant interval_decode(Jsonb *interval)
{
    IntervalGrant grant = {.kind = interval_member(interval, "type"),
                           .lower = interval_member(interval, "lower"),
                           .upper = interval_member(interval, "upper")};
    const char *bounds = interval_member(interval, "bounds");

    if (grant.kind == NULL || bounds == NULL || strlen(bounds) != 2 || (grant.lower == NULL && grant.upper == NULL)) {
        interval_mismatch("An interval needs a type, bounds and one endpoint.");
    }

    grant.lower_inclusive = bounds[0] == '[';
    grant.upper_inclusive = bounds[1] == ']';
    return grant;
}

/** Count the digits before the point of a printed number, without sign and leading zeros. */
static int integer_digits(const char *printed)
{
    const char *cursor = printed + (printed[0] == '-' ? 1 : 0);
    int digits = 0;

    while (*cursor == '0') {
        cursor++;
    }

    while (*cursor >= '0' && *cursor <= '9') {
        digits++;
        cursor++;
    }

    return digits;
}

/** Read a numeric bound, and keep it in its shortest form: 1.500 becomes 1.5. A NaN or an infinity has no exact form.
 */
static NumberBound number_bound(const char *text)
{
    NumberBound bound = {.text = NULL, .fraction = 0, .integer = 0};
    Datum value;

    if (text == NULL) {
        return bound;
    }

    value = DirectFunctionCall3(numeric_in, CStringGetDatum(text), ObjectIdGetDatum(InvalidOid),
                                Int32GetDatum(INTERVAL_NO_TYPMOD));

    if (numeric_is_nan(DatumGetNumeric(value)) || numeric_is_inf(DatumGetNumeric(value))) {
        interval_mismatch("An interval bound is not finite.");
    }

    value = DirectFunctionCall1(numeric_trim_scale, value);
    bound.text = DatumGetCString(DirectFunctionCall1(numeric_out, value));
    bound.fraction = DatumGetInt32(DirectFunctionCall1(numeric_scale, value));
    bound.integer = integer_digits(bound.text);
    return bound;
}

/** Read a whole number from the first length bytes of a text. PostgreSQL parses it and raises an error for a bad one.
 */
static int whole_number(const char *text, size_t length)
{
    return (int)pg_strtoint32(pnstrdup(text, length));
}

/** Read DECIMAL(p,s) or NUMERIC(p,s), and return false for any other text. */
static bool decimal_shape(const char *type, ColumnShape *shape)
{
    static const char *const prefixes[INTERVAL_DECIMAL_WORDS] = {"DECIMAL(", "NUMERIC("};
    const size_t size = strlen(type);

    for (size_t index = 0; index < INTERVAL_DECIMAL_WORDS; index++) {
        const size_t length = strlen(prefixes[index]);
        size_t comma = length;

        if (strncmp(type, prefixes[index], length) != 0 || size < length + 3 || type[size - 1] != ')') {
            continue;
        }

        while (comma < size && type[comma] != ',') {
            comma++;
        }

        if (comma + 2 >= size) {
            return false;
        }

        shape->scale = whole_number(type + comma + 1, size - comma - 2);
        shape->digits = whole_number(type + length, comma - length) - shape->scale;
        return true;
    }

    return false;
}

/** The shape of a number column. A column that holds no number cannot take a numeric interval. */
static ColumnShape column_shape(const char *type)
{
    ColumnShape shape = {.exact = true, .digits = 0, .scale = 0};

    for (size_t index = 0; index < INTERVAL_INTEGER_TYPES; index++) {
        if (strcmp(type, integer_types[index].name) == 0) {
            shape.digits = integer_types[index].digits;
            return shape;
        }
    }

    if (decimal_shape(type, &shape)) {
        return shape;
    }

    for (size_t index = 0; index < INTERVAL_FLOAT_TYPES; index++) {
        if (strcmp(type, float_types[index]) == 0) {
            shape.exact = false;
            return shape;
        }
    }

    interval_mismatch("The column holds no number.");
}

/** Render a numeric interval. An exact type holds both sides at one scale, so the column and each bound are cast to
 * DECIMAL(38,s) and DuckDB rounds neither. A float compares as it is. */
static IntervalOperand number_operand(const IntervalGrant *grant, const IntervalColumn *column)
{
    const NumberBound low = number_bound(grant->lower);
    const NumberBound high = number_bound(grant->upper);
    const ColumnShape shape = column_shape(column->type);
    const char *name = pg_data_proxy_duckdb_identifier(column->name);
    IntervalOperand operand = {.column = name, .lower = low.text, .upper = high.text};
    int fraction = Max(shape.scale, low.fraction);
    int widest = Max(shape.digits, low.integer);
    const char *cast;

    fraction = Max(fraction, high.fraction);
    widest = Max(widest, high.integer);

    if (shape.exact && widest + fraction > INTERVAL_DECIMAL_DIGITS) {
        interval_mismatch("An interval bound and the column do not fit one DECIMAL(38,s).");
    }

    if (!shape.exact || fraction == 0) {
        return operand;
    }

    cast = psprintf("DECIMAL(%d,%d)", INTERVAL_DECIMAL_DIGITS, fraction);
    operand.column = psprintf("CAST(%s AS %s)", name, cast);

    if (low.text != NULL) {
        operand.lower = psprintf("CAST(%s AS %s)", quote_literal_cstr(low.text), cast);
    }

    if (high.text != NULL) {
        operand.upper = psprintf("CAST(%s AS %s)", quote_literal_cstr(high.text), cast);
    }

    return operand;
}

/** Find the kind of a temporal interval, and require a column that can hold it. */
static const TemporalKind *temporal_kind(const IntervalGrant *grant, const IntervalColumn *column)
{
    for (size_t index = 0; index < INTERVAL_TEMPORAL_KINDS; index++) {
        const TemporalKind *kind = &temporal_kinds[index];

        if (strcmp(grant->kind, kind->name) != 0) {
            continue;
        }

        for (size_t slot = 0; kind->columns[slot] != NULL; slot++) {
            if (strcmp(column->type, kind->columns[slot]) == 0) {
                return kind;
            }
        }

        interval_mismatch("The column type does not hold this kind of interval.");
    }

    interval_mismatch("The interval type is not supported.");
}

/** Render one temporal bound as a typed DuckDB literal. PostgreSQL reads the bound and prints it in ISO form in UTC,
 * so the literal does not depend on the session. */
static const char *temporal_literal(const TemporalKind *kind, const char *bound)
{
    Oid input;
    Oid ioparam;
    Oid output;
    bool varlena;
    Datum value;

    getTypeInputInfo(kind->type, &input, &ioparam);
    getTypeOutputInfo(kind->type, &output, &varlena);
    value = OidInputFunctionCall(input, pstrdup(bound), ioparam, INTERVAL_NO_TYPMOD);
    return psprintf("%s %s", kind->duckdb, quote_literal_cstr(pg_data_proxy_temporal_output(output, value)));
}

/** Render a date, timestamp or timestamptz interval. The column type must be the kind of the interval. */
static IntervalOperand temporal_operand(const IntervalGrant *grant, const IntervalColumn *column)
{
    const TemporalKind *kind = temporal_kind(grant, column);
    IntervalOperand operand = {.column = pg_data_proxy_duckdb_identifier(column->name), .lower = NULL, .upper = NULL};

    if (grant->lower != NULL) {
        operand.lower = temporal_literal(kind, grant->lower);
    }

    if (grant->upper != NULL) {
        operand.upper = temporal_literal(kind, grant->upper);
    }

    return operand;
}

/** Join the column and the bounds. The isfinite guard keeps an infinite value out of an interval that has an open end.
 */
static const char *interval_condition(const IntervalGrant *grant, const IntervalOperand *operand)
{
    StringInfoData condition;

    initStringInfo(&condition);
    appendStringInfo(&condition, "(isfinite(%s)", operand->column);

    if (operand->lower != NULL) {
        appendStringInfo(&condition, " AND %s %s %s", operand->column, grant->lower_inclusive ? ">=" : ">",
                         operand->lower);
    }

    if (operand->upper != NULL) {
        appendStringInfo(&condition, " AND %s %s %s", operand->column, grant->upper_inclusive ? "<=" : "<",
                         operand->upper);
    }

    appendStringInfoChar(&condition, ')');
    return condition.data;
}

/** Render a stored interval for the policy renderer and the SQL diagnostic binding. */
const char *pg_data_proxy_render_interval(Jsonb *interval, const char *name, const char *type)
{
    const IntervalGrant grant = interval_decode(interval);
    const IntervalColumn column = {.name = name, .type = type};
    const IntervalOperand operand =
        strcmp(grant.kind, "number") == 0 ? number_operand(&grant, &column) : temporal_operand(&grant, &column);

    return interval_condition(&grant, &operand);
}

/** Render the condition that keeps the rows inside one interval grant, as DuckDB SQL for one column. */
Datum pg_data_proxy_interval_filter(PG_FUNCTION_ARGS)
{
    PG_RETURN_TEXT_P(cstring_to_text(pg_data_proxy_render_interval(
        PG_GETARG_JSONB_P(0), text_to_cstring(PG_GETARG_TEXT_PP(2)), text_to_cstring(PG_GETARG_TEXT_PP(1)))));
}
