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

/** Table options override the supported server defaults. */
const char *pg_data_proxy_table_option(Oid relation, const char *name)
{
    const ForeignTable *table = GetForeignTable(relation);
    DefElem *option = find_option(table->options, name);

    if (option == NULL) {
        option = find_option(GetForeignServer(table->serverid)->options, name);
    }

    return option != NULL ? defGetString(option) : NULL;
}

/** Resolve a public startup cost, with table options overriding server options. */
Cost pg_data_proxy_startup_cost(Oid relation)
{
    const char *value = pg_data_proxy_table_option(relation, "startup_cost");
    double cost = PG_DATA_PROXY_STARTUP_COST;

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
        pg_data_proxy_invalid_parameter("unique_key must name a column of the foreign table");
    }

    return key;
}

enum { OPTION_SUGGESTION_DISTANCE = 4 };

static const struct {
    const char *name;
    const char *message;
} options_table[] = {
    {"rows", "invalid public row estimate"},
    {"startup_cost", "invalid public startup cost"},
    {"unique_key", "invalid unique_key option"},
    {"backends", "invalid backends option"},
};

static void parse_backend_entry(char *name)
{
    char *source = (strchr)(name, ':');

    if (source != NULL) {
        if (source == name || source[1] == '\0') {
            pg_data_proxy_invalid_parameter("backends contains an empty entry");
        }
        if ((strchr)(source + 1, ':') != NULL) {
            pg_data_proxy_invalid_parameter("a backend entry accepts one source suffix");
        }
        *source = '\0';
    }
    if (*name < 'a' || *name > 'z' || strspn(name, "abcdefghijklmnopqrstuvwxyz0123456789_") != strlen(name)) {
        pg_data_proxy_invalid_parameter("invalid backend name");
    }
}

/** Parse the backend grammar once, without identifier truncation or case folding. */
static List *backend_names(const char *value)
{
    List *names;
    char *copy;

    if (value == NULL || *value == '\0') {
        pg_data_proxy_invalid_parameter("backends requires a nonempty backend list");
    }
    for (const char *cursor = value; *cursor != '\0'; cursor++) {
        if (*cursor == '"' || isspace((unsigned char)*cursor) || iscntrl((unsigned char)*cursor)) {
            pg_data_proxy_invalid_parameter("invalid character in backends option");
        }
    }
    copy = pstrdup(value);
    if (!SplitGUCList(copy, ',', &names) || names == NIL) {
        pg_data_proxy_invalid_parameter("backends contains an empty entry");
    }
    foreach_ptr(char, name, names)
    {
        parse_backend_entry(name);
    }
    return names;
}

List *pg_data_proxy_backend_names(Oid table)
{
    return backend_names(pg_data_proxy_table_option(table, "backends"));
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

/** Suggest the closest table option, or identify the supported option context. */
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

static void validate_value(DefElem *option, const char *message)
{
    const char *value = defGetString(option);
    double estimate;

    if (strcmp(option->defname, "backends") == 0) {
        (void)backend_names(value);
    } else if (strcmp(option->defname, "unique_key") == 0 ? *value == '\0'
                                                          : !pg_data_proxy_parse_estimate(value, &estimate)) {
        pg_data_proxy_invalid_parameter(message);
    }
}

static const char *option_message(const char *name, Oid context)
{
    if (context != ForeignTableRelationId &&
        !(context == ForeignServerRelationId && strcmp(name, "startup_cost") == 0)) {
        return NULL;
    }
    for (size_t index = 0; index < lengthof(options_table); index++) {
        if (strcmp(name, options_table[index].name) == 0) {
            return options_table[index].message;
        }
    }
    return NULL;
}

PG_FUNCTION_INFO_V1(pg_data_proxy_validator);

/** Accept backend lists, source types and finite public row estimates. */
Datum pg_data_proxy_validator(PG_FUNCTION_ARGS)
{
    List *options = untransformRelOptions(PG_GETARG_DATUM(0));
    Oid context = PG_GETARG_OID(1);
    bool backends = false;

    foreach_node(DefElem, option, options)
    {
        const char *value = defGetString(option);
        const char *message = option_message(option->defname, context);

        if (context == AttributeRelationId && strcmp(option->defname, "source_type") == 0) {
            if (*value == '\0') {
                pg_data_proxy_invalid_parameter("source_type requires a nonempty type name");
            }
            continue;
        }
        if (message == NULL) {
            invalid_option(option->defname, context);
        }
        validate_value(option, message);
        backends |= strcmp(option->defname, "backends") == 0;
    }
    if (context == ForeignTableRelationId && !backends) {
        pg_data_proxy_invalid_parameter("backends is required");
    }
    PG_RETURN_VOID();
}
