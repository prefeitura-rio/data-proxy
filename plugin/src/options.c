#include "postgres.h"
#include "pg_data_proxy.h"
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
#include "utils/varlena.h"
#include <ctype.h>
#include <math.h>

/**
 * Parse a finite, nonnegative estimate; preserve output on failure. parse_real skips white space on both sides, and the
 * public estimate allows none.
 * @pre output is non-NULL.
 */
bool pg_data_proxy_parse_rows(const char *input, double *output)
{
    double value;

    if (input == NULL || *input == '\0' || isspace((unsigned char)*input) ||
        isspace((unsigned char)input[strlen(input) - 1])) {
        return false;
    }

    if (!parse_real(input, &value, 0, NULL) || !isfinite(value) || value < 0) {
        return false;
    }

    *output = value;
    return true;
}

/** Return the named option of a foreign table, or NULL when absent. */
static DefElem *find_option(Oid relation, const char *name)
{
    foreach_node(DefElem, option, GetForeignTable(relation)->options)
    {
        if (strcmp(option->defname, name) == 0) {
            return option;
        }
    }

    return NULL;
}

/** Return the text of a foreign-table option, or NULL when absent. */
const char *pg_data_proxy_table_option(Oid relation, const char *name)
{
    DefElem *option = find_option(relation, name);

    return option != NULL ? defGetString(option) : NULL;
}

/** Return a boolean foreign-table option, or the fallback when absent. defGetBoolean raises PostgreSQL's own error for
 * a value that is not a boolean. */
bool pg_data_proxy_switch(Oid relation, const char *name, bool fallback)
{
    DefElem *option = find_option(relation, name);

    return option != NULL ? defGetBoolean(option) : fallback;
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
    const Oid result = get_func_rettype(function);

    if (!HeapTupleIsValid(extension_tuple) || !HeapTupleIsValid(function_tuple)) {
        elog(ERROR, "pg_data_proxy catalog lookup failed");
    }

    extension_row = (Form_pg_extension)GETSTRUCT(extension_tuple);
    function_row = (Form_pg_proc)GETSTRUCT(function_tuple);
    trusted = get_func_namespace(function) == extension_row->extnamespace &&
              function_row->proowner == extension_row->extowner && function_row->prosecdef &&
              func_volatile(function) == PROVOLATILE_STABLE && get_func_retset(function) &&
              (result == RECORDOID || get_typtype(result) != TYPTYPE_PSEUDO);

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
    if (!pushdown) {
        pg_data_proxy_reject(relation, PROXY_REASON_PUSHDOWN_GUC_OFF);
        return true;
    }

    if (!pg_data_proxy_switch(oid, "pushdown", true)) {
        pg_data_proxy_reject(relation, PROXY_REASON_PUSHDOWN_TABLE_OFF);
        return true;
    }

    return false;
}

/** What the options of one statement say, for the checks that need the whole set. PostgreSQL rejects a repeated option
 * before the validator runs, so the validator never sees a name twice. */
typedef struct SeenOptions {
    bool read;
    bool aggregate;
    bool aggregation_enabled;
} SeenOptions;

/** The largest edit distance at which a name is suggested, as in postgres_fdw. */
enum { OPTION_SUGGESTION_DISTANCE = 4 };

/** Accept a trusted read function. */
static void validate_read(DefElem *option, SeenOptions *seen)
{
    seen->read = true;
    pg_data_proxy_executor_function(defGetString(option));
}

/** Accept a trusted aggregate function. */
static void validate_aggregate(DefElem *option, SeenOptions *seen)
{
    pg_data_proxy_aggregate_function(defGetString(option));
    seen->aggregate = true;
}

/** Accept a boolean aggregation switch. */
static void validate_aggregation(DefElem *option, SeenOptions *seen)
{
    seen->aggregation_enabled = defGetBoolean(option);
}

/** Accept a boolean switch. */
static void validate_switch(DefElem *option, SeenOptions *seen)
{
    (void)seen;
    (void)defGetBoolean(option);
}

/** Accept the unique key as a non-empty column name. */
static void validate_unique_key(DefElem *option, SeenOptions *seen)
{
    (void)seen;
    if (*defGetString(option) == '\0') {
        invalid_parameter("invalid unique_key option");
    }
}

/** Accept an ordered backend list. Source suffixes belong only to the baked DuckDB backend. */
static void validate_backends(DefElem *option, SeenOptions *seen)
{
    const char *value = defGetString(option);
    const char *start = value;
    bool source = false;

    (void)seen;
    if (*value == '\0') {
        invalid_parameter("backends requires a nonempty backend list");
    }
    for (const char *cursor = value;; cursor++) {
        if (*cursor == ',' || *cursor == '\0') {
            if (cursor == start || cursor[-1] == ':') {
                invalid_parameter("backends contains an empty entry");
            }
            if (*cursor == '\0') {
                break;
            }
            start = cursor + 1;
            source = false;
        } else if (*cursor == ':') {
            if (source || cursor - start != (ptrdiff_t)strlen("duckdb") ||
                strncmp(start, "duckdb", strlen("duckdb")) != 0) {
                invalid_parameter("only duckdb backends accept a source suffix");
            }
            source = true;
        } else if (!((*cursor >= 'a' && *cursor <= 'z') || (*cursor >= '0' && *cursor <= '9') || *cursor == '_')) {
            invalid_parameter("invalid character in backends option");
        }
    }
}

/** Accept the public row estimate. */
static void validate_rows(DefElem *option, SeenOptions *seen)
{
    double rows;

    (void)seen;
    if (!pg_data_proxy_parse_rows(defGetString(option), &rows)) {
        invalid_parameter("invalid public row estimate");
    }
}

/** The options of a foreign table, each with the check that accepts its value. */
static const struct {
    const char *name;
    void (*validate)(DefElem *option, SeenOptions *seen);
} options_table[] = {
    {"read_function", validate_read},      {"rows", validate_rows},
    {"ordering", validate_switch},         {"aggregate_function", validate_aggregate},
    {"aggregation", validate_aggregation}, {"pushdown", validate_switch},
    {"unique_key", validate_unique_key},   {"backends", validate_backends},
};

/** Return the check of a supported option, or NULL for another name. */
static void (*option_check(const char *name))(DefElem *, SeenOptions *)
{
    for (size_t i = 0; i < lengthof(options_table); i++) {
        if (strcmp(name, options_table[i].name) == 0) {
            return options_table[i].validate;
        }
    }

    return NULL;
}

/** Return the supported option name that is closest to the given name, or NULL when none is near. */
static const char *closest_option(const char *name)
{
    ClosestMatchState match;

    initClosestMatch(&match, name, OPTION_SUGGESTION_DISTANCE);
    for (size_t i = 0; i < lengthof(options_table); i++) {
        updateClosestMatch(&match, options_table[i].name);
    }

    return getClosestMatch(&match);
}

/** Raise the error for an option that the context does not accept. A foreign table gets the closest option name as a
 * hint, as postgres_fdw does. A server has no options, so the hint says that. */
static pg_noreturn void invalid_option(const char *name, Oid context)
{
    const char *closest = context == ForeignTableRelationId ? closest_option(name) : NULL;

    ereport(ERROR, (errcode(ERRCODE_FDW_INVALID_OPTION_NAME), errmsg("invalid pg_data_proxy option: %s", name),
                    context != ForeignTableRelationId ? errhint("Only a foreign table has options.")
                    : closest != NULL                 ? errhint("Perhaps you meant the option \"%s\".", closest)
                                                      : 0));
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

    foreach_node(DefElem, option, options)
    {
        void (*check)(DefElem *, SeenOptions *) =
            context == ForeignTableRelationId ? option_check(option->defname) : NULL;

        if (check == NULL) {
            invalid_option(option->defname, context);
        }

        check(option, &seen);
    }

    validate_required(context, &seen);
    PG_RETURN_VOID();
}
