#include "postgres.h"
#include "options.h"
#include "plan.h"
#include "predicates.h"
#include "access/htup_details.h"
#include "access/reloptions.h"
#include "catalog/pg_extension.h"
#include "catalog/pg_foreign_table.h"
#include "catalog/pg_proc.h"
#include "catalog/pg_type.h"
#include "commands/defrem.h"
#include "commands/extension.h"
#include "foreign/foreign.h"
#include "funcapi.h"
#include "parser/parse_func.h"
#include "utils/builtins.h"
#include "utils/guc.h"
#include "utils/lsyscache.h"
#include "utils/regproc.h"
#include "utils/syscache.h"
#include <ctype.h>
#include <errno.h>
#include <math.h>
#include <stdlib.h>

/**
 * Parse a finite, nonnegative estimate; preserve output on failure.
 * @pre output is non-NULL.
 */
bool pg_data_proxy_parse_rows(const char *input, double *output)
{
    char *end;
    double value;

    if (input == NULL || *input == '\0' || isspace((unsigned char)*input)) {
        return false;
    }

    errno = 0;
    value = strtod(input, &end);
    if (end == input || *end != '\0' || errno == ERANGE || !isfinite(value) || value < 0) {
        return false;
    }

    *output = value;
    return true;
}

/** Return the named foreign-table option, or NULL when absent. */
const char *pg_data_proxy_table_option(Oid relation, const char *name)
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

/** Return the declared unique key column, or NULL. The column must exist in the foreign table. */
const char *pg_data_proxy_unique_key(Oid relation)
{
    const char *key = pg_data_proxy_table_option(relation, "unique_key");

    if (key != NULL && get_attnum(relation, key) <= 0) {
        invalid_parameter("unique_key must name a column of the foreign table");
    }

    return key;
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
Oid pg_data_proxy_executor_function(const char *name)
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
Oid pg_data_proxy_aggregate_function(const char *name)
{
    Oid function;
    Oid result;
    const char *column;

    if (name == NULL) {
        invalid_parameter("aggregate_function is required");
    }

    function = pg_data_proxy_executor_function(name);
    get_func_result_type(function, &result, NULL);
    column = get_func_result_name(function);

    if (result != TEXTARRAYOID || column == NULL || strcmp(column, "result") != 0) {
        invalid_parameter("aggregate_function must return TABLE(result text[])");
    }

    return function;
}

static bool pushdown = true;

/** Define the setting that turns every pushdown off. Only a superuser changes it. */
void pg_data_proxy_define_settings(void)
{
    DefineCustomBoolVariable("pg_data_proxy.pushdown", "Push predicates, ordering and aggregates to the reader.", NULL,
                             &pushdown, true, PGC_SUSET, 0, NULL, NULL, NULL);
    MarkGUCPrefixReserved("pg_data_proxy");
}

/** Report whether the setting or the table option turns pushdown off. The setting wins when both do. */
bool pg_data_proxy_pushdown_off(RelOptInfo *relation, Oid oid)
{
    const char *configured = pg_data_proxy_table_option(oid, "pushdown");
    bool enabled = true;

    if (!pushdown) {
        pg_data_proxy_reject(relation, PROXY_REASON_PUSHDOWN_GUC_OFF);
        return true;
    }

    if (configured != NULL && parse_bool(configured, &enabled) && !enabled) {
        pg_data_proxy_reject(relation, PROXY_REASON_PUSHDOWN_TABLE_OFF);
        return true;
    }

    return false;
}

/** Option names that the validator has already accepted for one foreign table. */
typedef struct SeenOptions {
    bool read;
    bool rows;
    bool ordering;
    bool pushdown;
    bool unique_key;
    bool aggregate;
    bool aggregation;
    bool aggregation_enabled;
} SeenOptions;

/** Report whether the name is a supported option. */
static bool option_known(const char *name)
{
    static const char *const names[] = {"read_function", "rows",     "ordering",  "aggregate_function",
                                        "aggregation",   "pushdown", "unique_key"};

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
    pg_data_proxy_executor_function(defGetString(option));
}

/** Accept the aggregate function once. */
static void validate_aggregate(DefElem *option, SeenOptions *seen)
{
    if (seen->aggregate) {
        invalid_parameter("duplicate aggregate_function option");
    }

    pg_data_proxy_aggregate_function(defGetString(option));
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

/** Accept one boolean switch once. */
static void validate_switch(DefElem *option, bool *seen)
{
    bool enabled;

    if (*seen || !parse_bool(defGetString(option), &enabled)) {
        invalid_parameter("invalid or duplicate switch option");
    }

    *seen = true;
}

/** Accept the unique key once, as a non-empty column name. */
static void validate_unique_key(DefElem *option, SeenOptions *seen)
{
    if (seen->unique_key || *defGetString(option) == '\0') {
        invalid_parameter("invalid or duplicate unique_key option");
    }

    seen->unique_key = true;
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
        validate_switch(option, &seen->ordering);
    } else if (strcmp(option->defname, "pushdown") == 0) {
        validate_switch(option, &seen->pushdown);
    } else if (strcmp(option->defname, "unique_key") == 0) {
        validate_unique_key(option, seen);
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

PG_FUNCTION_INFO_V1(pg_data_proxy_validator);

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
