#include "postgres.h"
#include "pg_data_proxy.h"
#include "access/reloptions.h"
#include "catalog/pg_attribute.h"
#include "catalog/pg_foreign_table.h"
#include "catalog/pg_foreign_server.h"
#include "commands/defrem.h"
#include "foreign/foreign.h"
#include "utils/builtins.h"
#include "utils/guc.h"
#include "utils/lsyscache.h"
#include "utils/varlena.h"
#include <ctype.h>
#include <math.h>

/**
 * Parse a finite, nonnegative estimate; preserve output on failure. parse_real skips white space on both sides, and the
 * public options allow none.
 * @pre output is non-NULL.
 */
bool pg_data_proxy_parse_estimate(const char *input, double *output)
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
static DefElem *find_option(const List *options, const char *name)
{
    foreach_node(DefElem, option, options)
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
    DefElem *option = find_option(GetForeignTable(relation)->options, name);

    return option != NULL ? defGetString(option) : NULL;
}

/** Raise an invalid-parameter error with a fixed message. */
static pg_noreturn void invalid_parameter(const char *message)
{
    ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE), errmsg("%s", message)));
}

/** Resolve a public startup cost, with table options overriding server options. */
Cost pg_data_proxy_startup_cost(Oid relation)
{
    const char *value = pg_data_proxy_table_option(relation, "startup_cost");
    double cost = PG_DATA_PROXY_STARTUP_COST;

    if (value == NULL) {
        DefElem *option = find_option(GetForeignServer(GetForeignTable(relation)->serverid)->options, "startup_cost");

        if (option != NULL) {
            value = defGetString(option);
        }
    }
    if (value != NULL && !pg_data_proxy_parse_estimate(value, &cost)) {
        ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE), errmsg("invalid public startup cost")));
    }
    return cost;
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

/** What the options of one statement say, for the checks that need the whole set. PostgreSQL rejects a repeated option
 * before the validator runs, so the validator never sees a name twice. */
typedef struct SeenOptions {
    bool backends;
} SeenOptions;

/** The largest edit distance at which a name is suggested, as in postgres_fdw. */
enum { OPTION_SUGGESTION_DISTANCE = 4 };

/** Accept the unique key as a non-empty column name. */
static void validate_unique_key(DefElem *option, SeenOptions *seen)
{
    (void)seen;
    if (*defGetString(option) == '\0') {
        invalid_parameter("invalid unique_key option");
    }
}

/** Accept an ordered backend list. Each backend validates its own source suffix. */
static void validate_backends(DefElem *option, SeenOptions *seen)
{
    const char *value = defGetString(option);
    const char *start = value;
    bool source = false;

    seen->backends = true;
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
            if (source || cursor == start) {
                invalid_parameter("a backend entry accepts one source suffix");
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
    if (!pg_data_proxy_parse_estimate(defGetString(option), &rows)) {
        invalid_parameter("invalid public row estimate");
    }
}

static void validate_startup_cost(DefElem *option, SeenOptions *seen)
{
    double cost;

    (void)seen;
    if (!pg_data_proxy_parse_estimate(defGetString(option), &cost)) {
        invalid_parameter("invalid public startup cost");
    }
}

/** The options of a foreign table, each with the check that accepts its value. */
static const struct {
    const char *name;
    void (*validate)(DefElem *option, SeenOptions *seen);
} options_table[] = {
    {"rows", validate_rows},
    {"startup_cost", validate_startup_cost},
    {"unique_key", validate_unique_key},
    {"backends", validate_backends},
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
    const char *hint = NULL;

    if (context == ForeignServerRelationId) {
        hint = "Use the startup_cost server option.";
    } else if (context != ForeignTableRelationId) {
        hint = "Use foreign-table options or the source_type column option.";
    } else {
        const char *closest = closest_option(name);

        if (closest != NULL) {
            hint = psprintf("Perhaps you meant the option \"%s\".", closest);
        }
    }
    ereport(ERROR, (errcode(ERRCODE_FDW_INVALID_OPTION_NAME), errmsg("invalid pg_data_proxy option: %s", name),
                    hint == NULL ? 0 : errhint("%s", hint)));
}

/** Require the backend contract. */
static void validate_required(Oid context, const SeenOptions *seen)
{
    if (context == ForeignTableRelationId && !seen->backends) {
        invalid_parameter("backends is required");
    }
}

PG_FUNCTION_INFO_V1(pg_data_proxy_validator);

/** Accept backend lists, source types and finite public row estimates. */
Datum pg_data_proxy_validator(PG_FUNCTION_ARGS)
{
    List *options = untransformRelOptions(PG_GETARG_DATUM(0));
    Oid context = PG_GETARG_OID(1);
    SeenOptions seen = {0};

    foreach_node(DefElem, option, options)
    {
        void (*check)(DefElem *, SeenOptions *) = NULL;

        if (context == ForeignTableRelationId) {
            check = option_check(option->defname);
        } else if (context == ForeignServerRelationId && strcmp(option->defname, "startup_cost") == 0) {
            check = validate_startup_cost;
        }

        if (context == AttributeRelationId && strcmp(option->defname, "source_type") == 0) {
            if (*defGetString(option) == '\0') {
                invalid_parameter("source_type requires a nonempty type name");
            }
        } else {
            if (check == NULL) {
                invalid_option(option->defname, context);
            }
            check(option, &seen);
        }
    }

    validate_required(context, &seen);
    PG_RETURN_VOID();
}
