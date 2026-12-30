#include "postgres.h"
#include "pg_data_proxy_duckdb.h"
#include "catalog/pg_type_d.h"
#include "executor/spi.h"
#include "fmgr.h"
#include "utils/fmgrprotos.h"
#include "lib/stringinfo.h"
#include "miscadmin.h"
#include "utils/builtins.h"

/** Fail rather than return a partial answer from a source that the composer does not support. */
static pg_noreturn void invalid_source(void)
{
    ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE), errmsg("invalid or unavailable plain-scan source")));
}

/** Read required string data from an access selection. SQL values remain literals, never SQL fragments. */
static const char *selection_text(JsonbContainer *selection, const char *name)
{
    const char *value = pg_data_proxy_json_text(selection, name);

    if (value == NULL) {
        invalid_source();
    }
    return value;
}

/** Quote every identifier: DuckDB and PostgreSQL reserve different words. */
const char *duckdb_identifier(const char *name)
{
    const char *quoted = quote_identifier(name);

    return quoted[0] == '"' ? quoted : psprintf("\"%s\"", quoted);
}

/** A range uses [lower, upper). A remainder also includes NULL, which belongs to no range partition. */
static void compose_selection(StringInfo sql, JsonbContainer *selection)
{
    enum { SELECTION_FIELDS = 4 };
    const char *kind;
    const char *column;

    if (!JsonContainerIsObject(selection)) {
        invalid_source();
    }
    kind = selection_text(selection, "type");
    if (strcmp(kind, "all") == 0) {
        if (JsonContainerSize(selection) != 1) {
            invalid_source();
        }
        appendStringInfoString(sql, "TRUE");
        return;
    }
    if (JsonContainerSize(selection) != SELECTION_FIELDS) {
        invalid_source();
    }
    column = duckdb_identifier(selection_text(selection, "column"));
    if (strcmp(kind, "range") == 0) {
        appendStringInfo(sql, "(%s >= %s AND %s < %s)", column, quote_literal_cstr(selection_text(selection, "lower")),
                         column, quote_literal_cstr(selection_text(selection, "upper")));
    } else if (strcmp(kind, "remainder") == 0) {
        appendStringInfo(sql, "(%s IS NULL OR %s < %s OR %s >= %s)", column, column,
                         quote_literal_cstr(selection_text(selection, "start")), column,
                         quote_literal_cstr(selection_text(selection, "end")));
    } else {
        invalid_source();
    }
}

/** An empty include holds no row. An empty exclude removes no row. */
static const char *compose_selections(Jsonb *selections)
{
    StringInfoData sql;

    if (!JB_ROOT_IS_ARRAY(selections)) {
        invalid_source();
    }
    initStringInfo(&sql);
    appendStringInfoString(&sql, "(FALSE");
    for (uint32 index = 0; index < JB_ROOT_COUNT(selections); index++) {
        const JsonbValue *value = getIthJsonbValueFromContainer(&selections->root, index);

        if (value->type != jbvBinary) {
            invalid_source();
        }
        appendStringInfoString(&sql, " OR ");
        compose_selection(&sql, value->val.binary.data);
    }
    appendStringInfoChar(&sql, ')');
    return sql.data;
}

/** Read a structured request member without treating scalar values as JSON containers. */
static Jsonb *compose_member(JsonbContainer *object, const char *name)
{
    JsonbValue value;

    if (!JsonContainerIsObject(object) || pg_data_proxy_json_get(object, name, &value) == NULL ||
        value.type != jbvBinary) {
        invalid_source();
    }
    return JsonbValueToJsonb(&value);
}

/** Render the trusted result columns by name. PostgreSQL applies their output types after DuckDB execution. */
static const char *compose_backend_columns(Jsonb *columns)
{
    StringInfoData sql;

    if (!JB_ROOT_IS_ARRAY(columns) || JB_ROOT_COUNT(columns) == 0) {
        invalid_source();
    }
    initStringInfo(&sql);
    for (uint32 index = 0; index < JB_ROOT_COUNT(columns); index++) {
        const JsonbValue *column = getIthJsonbValueFromContainer(&columns->root, index);

        if (column->type != jbvBinary || !JsonContainerIsObject(column->val.binary.data)) {
            invalid_source();
        }
        appendStringInfo(&sql, "%s%s", index == 0 ? "" : ", ",
                         duckdb_identifier(selection_text(column->val.binary.data, "name")));
    }
    return sql.data;
}

/** Catalog loaders are code owned by the extension owner, not fragments from a backend request. */
static const char *compose_source_reference(JsonbContainer *source, const char *schema, Jsonb *table)
{
    const char *name = selection_text(source, "name");
    const char *reference = selection_text(source, "reference");
    JsonbValue default_reference;
    Oid type = TEXTOID;
    Datum argument = CStringGetTextDatum(name);
    const char *function;
    const char *adapter;

    if (SPI_execute_with_args("SELECT type, scan_function, load FROM backends.duckdb__sources WHERE name = $1", 1,
                              &type, &argument, NULL, true, 1) != SPI_OK_SELECT) {
        invalid_source();
    }
    if (SPI_processed != 1) {
        duckdb_unknown_connection(name);
    }
    adapter = SPI_getvalue(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1);
    if (adapter == NULL) {
        invalid_source();
    }
    if (strcmp(adapter, "ducklake") == 0) {
        if (pg_data_proxy_json_get(&table->root, "source", &default_reference) != NULL &&
            default_reference.type == jbvString && default_reference.val.string.len == (int)strlen(reference) &&
            memcmp(default_reference.val.string.val, reference, strlen(reference)) == 0) {
            for (const char *cursor = reference; *cursor != '\0'; cursor++) {
                if (*cursor == '.') {
                    reference = cursor + 1;
                }
            }
        }
        return psprintf("%s.main.%s", schema, duckdb_identifier(reference));
    }
    function = SPI_getvalue(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 2);
    if (function == NULL) {
        invalid_source();
    }
    if (strcmp(adapter, "bigquery") == 0) {
        const char *loader = SPI_getvalue(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 3);

        if (loader == NULL) {
            invalid_source();
        }
        return psprintf("%s(%s, %s)", duckdb_identifier(function),
                        quote_literal_cstr(duckdb_bigquery_catalog(name, reference, loader)),
                        quote_literal_cstr(reference));
    }
    invalid_source();
}

/** Only the protocol type alphabet may enter SQL casts. */
static const char *predicate_type(const char *type)
{
    static const char *const types[] = {"bigint",    "boolean",     "uuid", "date",
                                        "timestamp", "timestamptz", "text", "numeric"};
    static const char *const casts[] = {"BIGINT",    "BOOLEAN",     "UUID",    "DATE",
                                        "TIMESTAMP", "TIMESTAMPTZ", "VARCHAR", "DECIMAL(38,18)"};

    for (size_t index = 0; index < lengthof(types); index++) {
        if (strcmp(type, types[index]) == 0) {
            return casts[index];
        }
    }
    invalid_source();
}

/** A value always remains a literal, including array elements and hostile text. */
static void predicate_value(StringInfo sql, const JsonbValue *value, const char *type)
{
    if (value->type == jbvNull) {
        appendStringInfo(sql, "CAST(NULL AS %s)", type);
    } else if (value->type == jbvString) {
        appendStringInfo(sql, "CAST(%s AS %s)",
                         quote_literal_cstr(pnstrdup(value->val.string.val, (size_t)value->val.string.len)), type);
    } else {
        invalid_source();
    }
}

/** Array comparisons preserve NULL arrays, NULL elements and empty arrays. */
static void predicate_array(StringInfo sql, const JsonbValue *value, const char *type)
{
    if (value->type == jbvNull) {
        appendStringInfo(sql, "CAST(NULL AS %s[])", type);
        return;
    }
    if (value->type != jbvBinary || !JsonContainerIsArray(value->val.binary.data)) {
        invalid_source();
    }
    appendStringInfoChar(sql, '[');
    for (uint32 index = 0; index < JsonContainerSize(value->val.binary.data); index++) {
        if (index != 0) {
            appendStringInfoChar(sql, ',');
        }
        predicate_value(sql, getIthJsonbValueFromContainer(value->val.binary.data, index), type);
    }
    appendStringInfo(sql, "]::%s[]", type);
}

/** No backend request can introduce an SQL operator outside this alphabet. */
static const char *predicate_operator(const char *operation)
{
    static const char *const names[] = {"eq", "neq", "lt", "lte", "gt", "gte", "distinct", "like"};
    static const char *const operators[] = {"=", "<>", "<", "<=", ">", ">=", "IS DISTINCT FROM", "LIKE"};

    for (size_t index = 0; index < lengthof(names); index++) {
        if (strcmp(names[index], operation) == 0) {
            return operators[index];
        }
    }
    invalid_source();
}

/** C-collation ILIKE folds ASCII only. DuckDB's Unicode ILIKE would widen its result. */
static void predicate_leaf(StringInfo sql, JsonbContainer *leaf)
{
    const char *column = duckdb_identifier(selection_text(leaf, "column"));
    const char *type = predicate_type(selection_text(leaf, "type"));
    const char *operation = selection_text(leaf, "op");
    JsonbValue value;

    if (pg_data_proxy_json_get(leaf, "value", &value) == NULL) {
        invalid_source();
    }
    if (strcmp(operation, "is_null") == 0 || strcmp(operation, "is_not_null") == 0) {
        appendStringInfo(sql, "%s IS %sNULL", column, strcmp(operation, "is_null") == 0 ? "" : "NOT ");
    } else if (strcmp(operation, "is_true") == 0 || strcmp(operation, "is_false") == 0 ||
               strcmp(operation, "is_unknown") == 0) {
        const char *test = strcmp(operation, "is_true") == 0 ? "TRUE" : "FALSE";

        if (strcmp(operation, "is_unknown") == 0) {
            test = "NULL";
        }
        appendStringInfo(sql, "%s IS %s", column, test);
    } else if (strcmp(operation, "eq_any") == 0 || strcmp(operation, "neq_all") == 0) {
        appendStringInfo(sql, "%s %s (", column, strcmp(operation, "eq_any") == 0 ? "= ANY" : "<> ALL");
        predicate_array(sql, &value, type);
        appendStringInfoChar(sql, ')');
    } else if (strcmp(operation, "ilike") == 0) {
        appendStringInfo(sql, "translate(%s,'ABCDEFGHIJKLMNOPQRSTUVWXYZ','abcdefghijklmnopqrstuvwxyz') LIKE translate(",
                         column);
        predicate_value(sql, &value, type);
        appendStringInfoString(sql, ",'ABCDEFGHIJKLMNOPQRSTUVWXYZ','abcdefghijklmnopqrstuvwxyz')");
        appendStringInfo(sql, " ESCAPE %s", quote_literal_cstr("\\"));
    } else {
        appendStringInfo(sql, "%s %s ", column, predicate_operator(operation));
        predicate_value(sql, &value, type);
        if (strcmp(operation, "like") == 0) {
            appendStringInfo(sql, " ESCAPE %s", quote_literal_cstr("\\"));
        }
    }
}

/** Boolean structure is implicit in the protocol. Every branch must remain under the policy boundary. */
static void predicate_tree(StringInfo sql, JsonbContainer *node)
{
    const char *operation = selection_text(node, "op");
    const bool negated = strcmp(operation, "not") == 0;
    const bool conjunction = strcmp(operation, "and") == 0;
    Jsonb *children;

    check_stack_depth();
    if (!negated && !conjunction && strcmp(operation, "or") != 0) {
        predicate_leaf(sql, node);
        return;
    }
    children = compose_member(node, "args");
    if (!JB_ROOT_IS_ARRAY(children) || JB_ROOT_COUNT(children) == 0 || (negated && JB_ROOT_COUNT(children) != 1)) {
        invalid_source();
    }
    appendStringInfoString(sql, negated ? "NOT (" : "(");
    for (uint32 index = 0; index < JB_ROOT_COUNT(children); index++) {
        const JsonbValue *child = getIthJsonbValueFromContainer(&children->root, index);

        if (child->type != jbvBinary || !JsonContainerIsObject(child->val.binary.data)) {
            invalid_source();
        }
        if (index != 0) {
            appendStringInfoString(sql, conjunction ? " AND " : " OR ");
        }
        appendStringInfoChar(sql, '(');
        predicate_tree(sql, child->val.binary.data);
        appendStringInfoChar(sql, ')');
    }
    appendStringInfoChar(sql, ')');
}

/** Apply predicates outside the policy-filtered union and before any top-N cut. */
static void compose_predicates(StringInfo sql, Jsonb *request)
{
    JsonbValue value;
    Jsonb *predicates;
    Jsonb *exact;

    if (pg_data_proxy_json_get(&request->root, "predicates", &value) == NULL) {
        return;
    }
    predicates = compose_member(&request->root, "predicates");
    exact = compose_member(&predicates->root, "exact");
    if (!JB_ROOT_IS_ARRAY(exact)) {
        invalid_source();
    }
    for (uint32 index = 0; index < JB_ROOT_COUNT(exact); index++) {
        const JsonbValue *leaf = getIthJsonbValueFromContainer(&exact->root, index);

        if (leaf->type != jbvBinary || !JsonContainerIsObject(leaf->val.binary.data)) {
            invalid_source();
        }
        appendStringInfoString(sql, " AND (");
        predicate_tree(sql, leaf->val.binary.data);
        appendStringInfoChar(sql, ')');
    }
}

/** The final PostgreSQL sort remains authoritative. Each backend supplies its own top-N candidates. */
static void compose_topn(StringInfo sql, Jsonb *request)
{
    JsonbValue value;

    if (pg_data_proxy_json_get(&request->root, "order", &value) != NULL) {
        Jsonb *order = compose_member(&request->root, "order");

        if (!JB_ROOT_IS_ARRAY(order) || JB_ROOT_COUNT(order) == 0) {
            invalid_source();
        }
        for (uint32 index = 0; index < JB_ROOT_COUNT(order); index++) {
            const JsonbValue *key = getIthJsonbValueFromContainer(&order->root, index);
            JsonbValue descending;
            JsonbValue nulls;

            if (key->type != jbvBinary || !JsonContainerIsObject(key->val.binary.data) ||
                pg_data_proxy_json_get(key->val.binary.data, "descending", &descending) == NULL ||
                pg_data_proxy_json_get(key->val.binary.data, "nulls_first", &nulls) == NULL ||
                descending.type != jbvBool || nulls.type != jbvBool) {
                invalid_source();
            }
            appendStringInfo(sql, "%s%s %s NULLS %s", index == 0 ? " ORDER BY " : ", ",
                             duckdb_identifier(selection_text(key->val.binary.data, "column")),
                             descending.val.boolean ? "DESC" : "ASC", nulls.val.boolean ? "FIRST" : "LAST");
        }
    }
    if (pg_data_proxy_json_get(&request->root, "limit", &value) != NULL) {
        int64 limit;

        if (value.type != jbvString) {
            invalid_source();
        }
        limit = pg_strtoint64(pnstrdup(value.val.string.val, (size_t)value.val.string.len));
        if (limit < 0) {
            invalid_source();
        }
        appendStringInfo(sql, " LIMIT " INT64_FORMAT, limit);
    }
}

/** Aggregate function names belong to a fixed alphabet, never owner or caller SQL fragments. */
static void compose_measure(StringInfo sql, JsonbContainer *measure)
{
    const char *function = selection_text(measure, "function");
    const char *name = selection_text(measure, "column");
    const char *output = selection_text(measure, "output");
    const char *column = name[0] == '\0' ? "*" : duckdb_identifier(name);

    if (strcmp(function, "approx_count_distinct") == 0) {
        enum { MIN_PRECISION = 4, MAX_PRECISION = 21 };
        Jsonb *arguments = compose_member(measure, "arguments");
        const JsonbValue *argument;
        int precision;

        if (!JB_ROOT_IS_ARRAY(arguments) || JB_ROOT_COUNT(arguments) != 1) {
            invalid_source();
        }
        argument = getIthJsonbValueFromContainer(&arguments->root, 0);
        if (argument == NULL || argument->type != jbvString) {
            invalid_source();
        }
        precision = pg_strtoint32(pnstrdup(argument->val.string.val, (size_t)argument->val.string.len));

        if (precision < MIN_PRECISION || precision > MAX_PRECISION || name[0] == '\0') {
            invalid_source();
        }
        appendStringInfo(sql,
                         "CAST(round(coalesce(datasketch_hll_estimate(datasketch_hll(%d, CAST(%s AS VARCHAR)) FILTER "
                         "(WHERE %s IS NOT NULL)),0)) AS BIGINT) AS %s",
                         precision, column, column, duckdb_identifier(output));
    } else if (strcmp(function, "avg") == 0) {
        appendStringInfo(sql, "SUM(%s) AS %s, COUNT(%s) AS %s", column, duckdb_identifier(psprintf("%s_sum", output)),
                         column, duckdb_identifier(psprintf("%s_count", output)));
    } else if (strcmp(function, "count") == 0 || strcmp(function, "sum") == 0 || strcmp(function, "min") == 0 ||
               strcmp(function, "max") == 0) {
        appendStringInfo(sql, "%s(%s) AS %s", function, column, duckdb_identifier(output));
    } else {
        invalid_source();
    }
}

/** Aggregate over the complete disjoint union, not separately over each source. */
static const char *compose_aggregate_projection(Jsonb *aggregate)
{
    Jsonb *groups = compose_member(&aggregate->root, "group_by");
    Jsonb *measures = compose_member(&aggregate->root, "measures");
    StringInfoData sql;
    bool first = true;

    if (!JB_ROOT_IS_ARRAY(groups) || !JB_ROOT_IS_ARRAY(measures) || JB_ROOT_COUNT(measures) == 0) {
        invalid_source();
    }
    initStringInfo(&sql);
    for (uint32 index = 0; index < JB_ROOT_COUNT(groups); index++) {
        const JsonbValue *group = getIthJsonbValueFromContainer(&groups->root, index);

        if (group->type != jbvBinary || !JsonContainerIsObject(group->val.binary.data)) {
            invalid_source();
        }
        appendStringInfo(&sql, "%s%s AS %s", first ? "" : ", ",
                         duckdb_identifier(selection_text(group->val.binary.data, "column")),
                         duckdb_identifier(selection_text(group->val.binary.data, "output")));
        first = false;
    }
    for (uint32 index = 0; index < JB_ROOT_COUNT(measures); index++) {
        const JsonbValue *measure = getIthJsonbValueFromContainer(&measures->root, index);

        if (measure->type != jbvBinary || !JsonContainerIsObject(measure->val.binary.data)) {
            invalid_source();
        }
        if (!first) {
            appendStringInfoString(&sql, ", ");
        }
        compose_measure(&sql, measure->val.binary.data);
        first = false;
    }
    return sql.data;
}

/** Group keys retain source names internally and expose only the planned result aliases. */
static void compose_group_by(StringInfo sql, Jsonb *aggregate)
{
    Jsonb *groups = compose_member(&aggregate->root, "group_by");

    for (uint32 index = 0; index < JB_ROOT_COUNT(groups); index++) {
        const JsonbValue *group = getIthJsonbValueFromContainer(&groups->root, index);

        appendStringInfo(sql, "%s%s", index == 0 ? " GROUP BY " : ", ",
                         duckdb_identifier(selection_text(group->val.binary.data, "column")));
    }
}

/** Consume the authorized protocol request. Do not resolve claims or access again inside a backend. */
const char *duckdb_compose_request(Jsonb *request)
{
    Jsonb *table = compose_member(&request->root, "table");
    Jsonb *sources = compose_member(&request->root, "sources");
    Jsonb *policy_data = compose_member(&request->root, "policy");
    const char *policy = duckdb_render_policy(policy_data);
    JsonbValue aggregate_value;
    Jsonb *aggregate = NULL;
    const char *columns;
    const char *projection = "*";
    const char *schema_name = selection_text(&table->root, "schema");
    Jsonb *settings = compose_member(&table->root, "settings");
    const char *path = pg_data_proxy_json_text(&settings->root, "data_path");
    const char *schema = duckdb_identifier(duckdb_ducklake_catalog(schema_name, path == NULL ? "" : path));
    StringInfoData sql;

    if (policy == NULL || !JB_ROOT_IS_ARRAY(sources) || JB_ROOT_COUNT(sources) == 0) {
        invalid_source();
    }
    if (pg_data_proxy_json_get(&request->root, "aggregate", &aggregate_value) != NULL) {
        aggregate = compose_member(&request->root, "aggregate");
        projection = compose_aggregate_projection(aggregate);
    }
    columns = aggregate == NULL ? compose_backend_columns(compose_member(&request->root, "columns")) : "*";
    initStringInfo(&sql);
    appendStringInfo(&sql, "SELECT %s FROM (", projection);
    for (uint32 index = 0; index < JB_ROOT_COUNT(sources); index++) {
        const JsonbValue *value = getIthJsonbValueFromContainer(&sources->root, index);
        JsonbContainer *source;
        const char *include;
        const char *exclude;

        if (value->type != jbvBinary || !JsonContainerIsObject(value->val.binary.data)) {
            invalid_source();
        }
        source = value->val.binary.data;
        include = compose_selections(compose_member(source, "include"));
        exclude = compose_selections(compose_member(source, "exclude"));
        appendStringInfo(&sql, "%sSELECT %s FROM %s", index == 0 ? "" : " UNION ALL ", columns,
                         compose_source_reference(source, schema, table));
        appendStringInfo(&sql, " WHERE %s AND %s AND NOT coalesce(%s, FALSE)", policy, include, exclude);
    }
    appendStringInfoString(&sql, ") AS proxy_sources WHERE TRUE");
    compose_predicates(&sql, request);
    if (aggregate != NULL) {
        compose_group_by(&sql, aggregate);
    }
    compose_topn(&sql, request);
    return sql.data;
}
