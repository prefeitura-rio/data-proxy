#include "postgres.h"
#include "pg_data_proxy.h"
#include "access/stratnum.h"
#include "access/transam.h"
#include "catalog/pg_type_d.h"
#include "common/int.h"
#include "executor/executor.h"
#include "executor/spi.h"
#include "commands/defrem.h"
#include "foreign/foreign.h"
#include "utils/numeric.h"
#include "lib/stringinfo.h"
#include "mb/pg_wchar.h"
#include "miscadmin.h"
#include "nodes/makefuncs.h"
#include "nodes/nodeFuncs.h"
#include "optimizer/clauses.h"
#include "optimizer/optimizer.h"
#include "optimizer/restrictinfo.h"
#include "optimizer/tlist.h"
#include "utils/array.h"
#include "utils/builtins.h"
#include "utils/json.h"
#include "utils/lsyscache.h"
#include "utils/memutils.h"
#include "utils/pg_locale.h"
#include "utils/typcache.h"
#include "utils/guc.h"
#include "nodes/miscnodes.h"

/** Read only declared registry metadata. Native table access avoids recursively invoking another engine's planner hook.
 */
static List *read_capabilities(Oid table)
{
    char *entries = pstrdup(pg_data_proxy_table_option(table, "backends"));
    char *cursor = NULL;
    char *entry = strtok_r(entries, ",", &cursor);
    List *result = NIL;

    while (entry != NULL) {
        entry[strcspn(entry, ":")] = '\0';
        result = lappend(result, pg_data_proxy_backend_capabilities(entry));
        entry = strtok_r(NULL, ",", &cursor);
    }
    return result;
}

/** Registry privileges must not depend on which request role prepares the query. */
List *pg_data_proxy_capabilities(Oid table)
{
    const ProxyOwnerContext context = pg_data_proxy_save_context();
    List *result = NIL;

    PG_TRY();
    {
        pg_data_proxy_enter_owner(&context);
        result = read_capabilities(table);
    }
    PG_CATCH();
    {
        pg_data_proxy_restore_context(&context);
        PG_RE_THROW();
    }
    PG_END_TRY();
    pg_data_proxy_restore_context(&context);
    return result;
}

/** The vocabulary is a JSON array, never a SQL or expression fragment. */
static bool contains_operation(JsonbContainer *container, const char *operation)
{
    if (!JsonContainerIsArray(container)) {
        return false;
    }
    for (uint32 index = 0; index < JsonContainerSize(container); index++) {
        const JsonbValue *item = getIthJsonbValueFromContainer(container, index);

        if (item->type == jbvString && item->val.string.len == (int)strlen(operation) &&
            memcmp(item->val.string.val, operation, strlen(operation)) == 0) {
            return true;
        }
    }
    return false;
}

/** One capability lookup keeps the three protocol keys together. */
typedef struct CapabilityQuery {
    const char *category;
    const char *type;
    const char *operation;
} CapabilityQuery;

/** A missing type or category declares no exact work. */
static bool document_capable(Jsonb *document, const CapabilityQuery *query)
{
    JsonbValue value;
    JsonbContainer *container;

    if (getKeyJsonValueFromContainer(&document->root, query->category, (int)strlen(query->category), &value) == NULL) {
        return false;
    }
    if (query->operation == NULL) {
        return value.type == jbvBool && value.val.boolean;
    }
    if (value.type != jbvBinary) {
        return false;
    }
    container = value.val.binary.data;
    if (query->type != NULL) {
        if (!JsonContainerIsObject(container) ||
            getKeyJsonValueFromContainer(container, query->type, (int)strlen(query->type), &value) == NULL ||
            value.type != jbvBinary) {
            return false;
        }
        container = value.val.binary.data;
    }
    return contains_operation(container, query->operation);
}

/** Missing declarations always mean local work, including an absent registry row. */
bool pg_data_proxy_capable(const List *capabilities, const char *category, const char *type, const char *operation)
{
    const CapabilityQuery query = {.category = category, .type = type, .operation = operation};

    if (capabilities == NIL) {
        return false;
    }
    foreach_ptr(Jsonb, document, capabilities)
    {
        if (!document_capable(document, &query)) {
            return false;
        }
    }
    return true;
}

/** The initial exact alphabet deliberately excludes floats, domains and unconstrained numerics. */
const char *pg_data_proxy_column_type(const Var *column)
{
    enum { NUMERIC_PRECISION_SHIFT = 16, NUMERIC_PRECISION_MAX = 18, NUMERIC_SCALE_MASK = 0x7ff };

    switch (column->vartype) {
    case INT8OID:
        return "bigint";
    case BOOLOID:
        return "boolean";
    case UUIDOID:
        return "uuid";
    case DATEOID:
        return "date";
    case TIMESTAMPOID:
        return "timestamp";
    case TIMESTAMPTZOID:
        return "timestamptz";
    case TEXTOID:
        return GetDatabaseEncoding() == PG_UTF8 ? "text" : NULL;
    case NUMERICOID:
        return column->vartypmod == -1 ||
                       (column->vartypmod >= (int32)VARHDRSZ &&
                        ((column->vartypmod - (int32)VARHDRSZ) >> NUMERIC_PRECISION_SHIFT) <= NUMERIC_PRECISION_MAX &&
                        ((column->vartypmod - (int32)VARHDRSZ) & NUMERIC_SCALE_MASK) <=
                            ((column->vartypmod - (int32)VARHDRSZ) >> NUMERIC_PRECISION_SHIFT))
                   ? "numeric"
                   : NULL;
    default:
        return NULL;
    }
}

/** Read a bounded unsigned parameter and advance only across its digits. */
static int source_parameter(const char **source)
{
    enum { MAX_DIGITS = 2, BASE = 10 };
    int value = 0;
    int digits = 0;

    while (**source >= '0' && **source <= '9' && digits < MAX_DIGITS) {
        value = (value * BASE) + (**source - '0');
        *source += 1;
        digits++;
    }
    return digits == 0 ? -1 : value;
}

/** Numeric placeholders describe a protocol precision, not an engine-specific spelling. */
static bool source_precision(const Var *column, int precision, int scale)
{
    enum { MAX_PRECISION = 18, PRECISION_SHIFT = 16, SCALE_MASK = 0x7ff };

    if (precision == -1 && scale == -1) {
        return true;
    }
    if (column->vartype != NUMERICOID || precision < 1 || precision > MAX_PRECISION || scale < 0 || scale > precision) {
        return false;
    }
    if (column->vartypmod >= (int32)VARHDRSZ) {
        const int modifier = column->vartypmod - (int)VARHDRSZ;
        return precision == (modifier >> PRECISION_SHIFT) && scale == (modifier & SCALE_MASK);
    }
    return column->vartypmod == -1;
}

/** Source templates contain only literal bytes and bounded precision/scale placeholders. */
static bool source_template(const char *pattern, const Var *column, const char *source)
{
    int precision = -1;
    int scale = -1;

    while (*pattern != '\0') {
        if (strncmp(pattern, "{p}", strlen("{p}")) == 0 || strncmp(pattern, "{s}", strlen("{s}")) == 0) {
            const bool is_precision = pattern[1] == 'p';
            const int value = source_parameter(&source);

            if (value < 0 || (is_precision ? precision != -1 : scale != -1)) {
                return false;
            }
            if (is_precision) {
                precision = value;
            } else {
                scale = value;
            }
            pattern += strlen("{p}");
        } else {
            if (*source == '\0' || pg_toupper((unsigned char)*pattern) != pg_toupper((unsigned char)*source)) {
                return false;
            }
            pattern++;
            source++;
        }
    }
    if (*source != '\0') {
        return false;
    }
    return source_precision(column, precision, scale);
}

/** Each backend owns its source vocabulary and exactness proof. The core knows only protocol type names. */
static bool source_declared(Jsonb *capability, const Var *column, const char *source)
{
    const char *type = pg_data_proxy_column_type(column);
    JsonbValue types;
    JsonbValue patterns;

    if (getKeyJsonValueFromContainer(&capability->root, "source_types", (int)strlen("source_types"), &types) == NULL ||
        types.type != jbvBinary || !JsonContainerIsObject(types.val.binary.data) ||
        getKeyJsonValueFromContainer(types.val.binary.data, type, (int)strlen(type), &patterns) == NULL ||
        patterns.type != jbvBinary || !JsonContainerIsArray(patterns.val.binary.data)) {
        return false;
    }
    for (uint32 index = 0; index < JsonContainerSize(patterns.val.binary.data); index++) {
        const JsonbValue *value = getIthJsonbValueFromContainer(patterns.val.binary.data, index);

        if (value->type == jbvString &&
            source_template(pnstrdup(value->val.string.val, (size_t)value->val.string.len), column, source)) {
            return true;
        }
    }
    return false;
}

/** An exact source declaration must hold for every configured backend, not merely the first source. */
bool pg_data_proxy_column_exact(Oid table, const Var *column)
{
    const char *source = NULL;
    const char *type = pg_data_proxy_column_type(column);
    List *capabilities;

    if (type == NULL) {
        return false;
    }
    foreach_node(DefElem, option, GetForeignColumnOptions(table, column->varattno))
    {
        if (strcmp(option->defname, "source_type") == 0) {
            source = defGetString(option);
        }
    }
    if (source == NULL || pg_strcasecmp(source, type) == 0) {
        return true;
    }
    capabilities = pg_data_proxy_capabilities(table);
    if (capabilities == NIL) {
        return false;
    }
    foreach_ptr(Jsonb, capability, capabilities)
    {
        if (!source_declared(capability, column, source)) {
            return false;
        }
    }
    return true;
}

/** A byte collation preserves both equality and ordering, including nondeterministic-collation exclusions. */
static bool byte_collation(Oid collation)
{
    const struct pg_locale_struct *locale;

    if (!OidIsValid(collation)) {
        return true;
    }
    locale = pg_newlocale_from_collation(collation);
    return locale->deterministic && locale->collate_is_c;
}

/** Bind scan-invariant values as the caller, never under owner privileges. */
static bool bound_value(Node *value)
{
    return !contain_var_clause(value) && !contain_subplans(value) && !contain_volatile_functions(value);
}

/** Accept only bare, non-null-extended columns belonging to this scan. */
static Var *scan_column(Node *node, const RelOptInfo *relation, Oid table)
{
    Var *column;

    if (!IsA(node, Var)) {
        return NULL;
    }
    column = castNode(Var, node);
    if ((Index)column->varno != relation->relid || column->varlevelsup != 0 || column->varattno <= 0 ||
        !bms_is_empty(column->varnullingrels) || !pg_data_proxy_column_exact(table, column) ||
        !byte_collation(column->varcollid)) {
        return NULL;
    }
    return column;
}

/** Classify built-in operators by their default btree family, not by user-controlled operator spelling. */
static const char *comparison(Oid operator, const Var *column)
{
    const TypeCacheEntry *entry = lookup_type_cache(column->vartype, TYPECACHE_BTREE_OPFAMILY);
    const Oid negator = get_negator(operator);

    if (operator >= FirstGenbkiObjectId || !OidIsValid(entry->btree_opf)) {
        return NULL;
    }
    switch (get_op_opfamily_strategy(operator, entry->btree_opf)) {
    case BTLessStrategyNumber:
        return "lt";
    case BTLessEqualStrategyNumber:
        return "lte";
    case BTEqualStrategyNumber:
        return "eq";
    case BTGreaterEqualStrategyNumber:
        return "gte";
    case BTGreaterStrategyNumber:
        return "gt";
    default:
        if (OidIsValid(negator) && get_op_opfamily_strategy(negator, entry->btree_opf) == BTEqualStrategyNumber) {
            return "neq";
        }
        return NULL;
    }
}

/** One leaf owns one runtime value, including a typed NULL for unary operations. */
typedef struct PredicatePlan {
    const RelOptInfo *relation;
    Oid table;
    List *capabilities;
    List *values;
    const Bitmapset *outer;
} PredicatePlan;

/** Preserve the column's representation. Integer widening in PostgreSQL comparisons remains exact. */
static bool compatible_value(Oid column, Oid value)
{
    return column == value || (column == INT8OID && (value == INT2OID || value == INT4OID));
}

/** Leaf metadata uses only PostgreSQL nodes so cached plans copy and serialize it safely. */
static List *leaf_plan(PredicatePlan *plan, const Var *column, const char *operation, Expr *value)
{
    const char *type;
    List *leaf;

    const Var *outer = IsA(value, Var) ? castNode(Var, value) : NULL;
    const bool parameter = outer != NULL && outer->varlevelsup == 0 && outer->varattno > 0 &&
                           bms_is_empty(outer->varnullingrels) && bms_is_member(outer->varno, plan->outer);

    if (column == NULL || operation == NULL || (!bound_value((Node *)value) && !parameter)) {
        return NIL;
    }
    type = pg_data_proxy_column_type(column);
    if (!pg_data_proxy_capable(plan->capabilities, "predicates", type, operation)) {
        return NIL;
    }
    leaf = list_make4(makeString(get_attname(plan->table, column->varattno, false)), makeString(pstrdup(type)),
                      makeString(pstrdup(operation)), makeInteger(list_length(plan->values)));
    plan->values = lappend(plan->values, value);
    return leaf;
}

static const Var *binary_column(const List *args, const PredicatePlan *plan, bool array, Oid *operator, Expr **value)
{
    const Var *column = scan_column(linitial(args), plan->relation, plan->table);

    *value = lsecond(args);
    if (column == NULL && !array && plan->outer != NULL) {
        column = scan_column(lsecond(args), plan->relation, plan->table);
        *value = linitial(args);
        *operator = get_commutator(*operator);
    }
    return column;
}

/** Recognize catalog comparison operators, including PostgreSQL ANY/ALL and DISTINCT encodings. */
static List *plan_binary(Node *clause, PredicatePlan *plan)
{
    const bool array = IsA(clause, ScalarArrayOpExpr);
    const List *args = array ? castNode(ScalarArrayOpExpr, clause)->args : castNode(OpExpr, clause)->args;
    Oid operator = array ? castNode(ScalarArrayOpExpr, clause)->opno : castNode(OpExpr, clause)->opno;
    const Var *column;
    Expr *value;
    Oid value_type;
    const char *operation;

    if (list_length(args) != 2 || !byte_collation(array ? castNode(ScalarArrayOpExpr, clause)->inputcollid
                                                        : castNode(OpExpr, clause)->inputcollid)) {
        return NIL;
    }
    column = binary_column(args, plan, array, &operator, &value);
    value_type = array ? get_element_type(exprType((Node *)value)) : exprType((Node *)value);
    if (column == NULL || !OidIsValid(operator) || !compatible_value(column->vartype, value_type)) {
        return NIL;
    }
    operation = comparison(operator, column);
    if (!array && operator < FirstGenbkiObjectId && column->vartype == TEXTOID) {
        const char *name = get_opname(operator);

        if (strcmp(name, "~~") == 0) {
            operation = "like";
        } else if (strcmp(name, "~~*") == 0 && pg_newlocale_from_collation(column->varcollid)->ctype_is_c) {
            operation = "ilike";
        }
    }
    if (operation == NULL) {
        return NIL;
    }
    if (array) {
        const bool any = castNode(ScalarArrayOpExpr, clause)->useOr;

        if (strcmp(operation, any ? "eq" : "neq") != 0) {
            return NIL;
        }
        operation = any ? "eq_any" : "neq_all";
    } else if (IsA(clause, DistinctExpr)) {
        if (strcmp(operation, "eq") != 0) {
            return NIL;
        }
        operation = "distinct";
    }
    return leaf_plan(plan, column, operation, value);
}

bool pg_data_proxy_parameter_clause(RelOptInfo *relation, Oid table, RestrictInfo *restriction)
{
    const OpExpr *clause;
    const Var *column;
    const Var *outer;
    Oid operator;
    const char *operation;

    if (!IsA(restriction->clause, OpExpr) || !join_clause_is_movable_to(restriction, relation)) {
        return false;
    }
    clause = castNode(OpExpr, restriction->clause);
    if (list_length(clause->args) != 2 || !IsA(linitial(clause->args), Var) || !IsA(lsecond(clause->args), Var) ||
        !byte_collation(clause->inputcollid)) {
        return false;
    }
    column = scan_column(linitial(clause->args), relation, table);
    outer = lsecond(clause->args);
    operator = clause->opno;
    if (column == NULL) {
        column = scan_column(lsecond(clause->args), relation, table);
        outer = linitial(clause->args);
        operator = get_commutator(operator);
    }
    if (column == NULL || !OidIsValid(operator) || outer->varno == (int)relation->relid || outer->varlevelsup != 0 ||
        outer->varattno <= 0 || !bms_is_empty(outer->varnullingrels) ||
        !compatible_value(column->vartype, outer->vartype)) {
        return false;
    }
    operation = comparison(operator, column);
    return operation != NULL && strcmp(operation, "eq") == 0;
}

/** PostgreSQL boolean tests do not share SQL three-valued comparison semantics. */
static const char *boolean_operation(BoolTestType test)
{
    switch (test) {
    case IS_TRUE:
        return "is_true";
    case IS_FALSE:
        return "is_false";
    case IS_UNKNOWN:
        return "is_unknown";
    case IS_NOT_TRUE:
    case IS_NOT_FALSE:
    case IS_NOT_UNKNOWN:
        return NULL;
    }
    return NULL;
}

/** Normalize built-in binary, scalar-array and unary clauses to the protocol alphabet. */
static List *plan_leaf(Node *clause, PredicatePlan *plan)
{
    const Var *column = NULL;
    const char *operation = NULL;

    if (IsA(clause, OpExpr) || IsA(clause, DistinctExpr) || IsA(clause, ScalarArrayOpExpr)) {
        return plan_binary(clause, plan);
    }
    if (IsA(clause, NullTest)) {
        const NullTest *test = castNode(NullTest, clause);

        column = test->argisrow ? NULL : scan_column((Node *)test->arg, plan->relation, plan->table);
        operation = test->nulltesttype == IS_NULL ? "is_null" : "is_not_null";
    } else if (IsA(clause, BooleanTest)) {
        const BooleanTest *test = castNode(BooleanTest, clause);

        column = scan_column((Node *)test->arg, plan->relation, plan->table);
        operation = boolean_operation(test->booltesttype);
    }
    if (column == NULL) {
        return NIL;
    }
    return leaf_plan(plan, column, operation, (Expr *)makeNullConst(column->vartype, -1, InvalidOid));
}

/** An incomplete OR or NOT must stay entirely local, including every bound value it would have evaluated. */
static List *plan_tree(Node *clause, PredicatePlan *plan, int depth)
{
    enum { MAX_PREDICATE_DEPTH = 32 };
    const int mark = list_length(plan->values);
    const BoolExpr *expression;
    List *children = NIL;

    check_stack_depth();
    if (depth > MAX_PREDICATE_DEPTH) {
        return NIL;
    }
    if (!IsA(clause, BoolExpr)) {
        return plan_leaf(clause, plan);
    }
    expression = castNode(BoolExpr, clause);
    foreach_ptr(Node, argument, expression->args)
    {
        List *child = plan_tree(argument, plan, depth + 1);

        if (child == NIL) {
            plan->values = list_truncate(plan->values, mark);
            return NIL;
        }
        children = lappend(children, child);
    }
    return list_make2(makeInteger((int)expression->boolop), children);
}

/** A constant fetch count includes OFFSET and refuses overflow, negative bounds and parameterized cuts. */
List *pg_data_proxy_constant_limit(const Query *query)
{
    const Const *count;
    int64 offset = 0;
    int64 fetch;

    if (query->limitCount == NULL || !IsA(query->limitCount, Const) || query->limitOption != LIMIT_OPTION_COUNT) {
        return NIL;
    }
    count = castNode(Const, query->limitCount);
    if (count->consttype != INT8OID || count->constisnull || DatumGetInt64(count->constvalue) < 0) {
        return NIL;
    }
    if (query->limitOffset != NULL) {
        const Const *skip;

        if (!IsA(query->limitOffset, Const)) {
            return NIL;
        }
        skip = castNode(Const, query->limitOffset);
        if (skip->consttype != INT8OID || skip->constisnull || DatumGetInt64(skip->constvalue) < 0) {
            return NIL;
        }
        offset = DatumGetInt64(skip->constvalue);
    }
    if (pg_add_s64_overflow(DatumGetInt64(count->constvalue), offset, &fetch)) {
        return NIL;
    }
    return list_make1(makeString(psprintf(INT64_FORMAT, fetch)));
}

/** A cut is safe only for a single plain relation, with every filter exact and no operations above the cut. */
static List *fetch_limit(const PlannerInfo *root, const List *order, bool exact)
{
    const Query *query = root->parse;

    if (!exact || (query->sortClause != NIL && order == NIL) || bms_membership(root->all_baserels) != BMS_SINGLETON ||
        query->hasAggs || query->hasWindowFuncs || query->hasTargetSRFs || query->distinctClause != NIL ||
        query->groupClause != NIL || query->setOperations != NULL || query->rowMarks != NIL) {
        return NIL;
    }
    return pg_data_proxy_constant_limit(query);
}

/** Do not claim pathkeys: PostgreSQL always sorts. Only an exact complete total order permits a backend cut. */
static List *plan_order(const PlannerInfo *root, const PredicatePlan *plan)
{
    List *result = NIL;
    const char *unique = pg_data_proxy_unique_key(plan->table);
    bool total = false;

    foreach_node(SortGroupClause, sort, root->parse->sortClause)
    {
        Node *expression = get_sortgroupclause_expr(sort, root->parse->targetList);
        const Var *column = scan_column(expression, plan->relation, plan->table);
        const char *name;
        const char *operation;

        if (column == NULL ||
            !pg_data_proxy_capable(plan->capabilities, "order", pg_data_proxy_column_type(column), "C")) {
            return NIL;
        }
        operation = comparison(sort->sortop, column);
        if (operation == NULL || (strcmp(operation, "lt") != 0 && strcmp(operation, "gt") != 0)) {
            return NIL;
        }
        name = get_attname(plan->table, column->varattno, false);
        total |= unique != NULL && strcmp(unique, name) == 0;
        result = lappend(result,
                         list_make4(makeString(pstrdup(name)), makeString(pstrdup(pg_data_proxy_column_type(column))),
                                    makeInteger(strcmp(operation, "gt") == 0), makeInteger(sort->nulls_first)));
    }
    return total ? result : NIL;
}

/** Keep all qualifications in PostgreSQL even when their exact form also reaches each backend. */
List *pg_data_proxy_plan(const PlannerInfo *root, RelOptInfo *relation, Oid table, List *clauses,
                         const Bitmapset *outer, List **values)
{
    PredicatePlan plan = {
        .relation = relation, .table = table, .capabilities = pg_data_proxy_capabilities(table), .outer = outer};
    List *predicates = NIL;
    List *order;
    List *limit;
    bool exact = true;

    foreach_node(RestrictInfo, restriction, clauses)
    {
        List *leaf = NIL;

        if (!restriction->pseudoconstant && restriction_is_securely_promotable(restriction, relation)) {
            leaf = plan_tree((Node *)restriction->clause, &plan, 0);
        }
        if (leaf != NIL) {
            predicates = lappend(predicates, leaf);
        } else {
            exact = false;
        }
    }
    order = plan_order(root, &plan);
    limit = pg_data_proxy_capable(plan.capabilities, "limit", NULL, NULL) ? fetch_limit(root, order, exact) : NIL;
    *values = plan.values;
    return list_make3(predicates, order, limit);
}

/** Reject unsupported numeric carriers rather than rounding an exact predicate. */
static void check_numeric_bound(Datum value, const char *printed)
{
    enum { BOUND_DIGITS = 18 };
    int digits = 0;

    for (const char *cursor = printed; *cursor != '\0'; cursor++) {
        digits += *cursor >= '0' && *cursor <= '9';
    }
    if (numeric_is_nan(DatumGetNumeric(value)) || numeric_is_inf(DatumGetNumeric(value)) || digits > BOUND_DIGITS) {
        ereport(ERROR,
                (errcode(ERRCODE_FEATURE_NOT_SUPPORTED), errmsg("numeric bound exceeds the exact backend carrier")));
    }
}

/** One canonical output path serves bound SQL expressions and typed RPC filters. */
const char *pg_data_proxy_bound_text(Oid type, Datum value)
{
    Oid output;
    bool varlena;
    const char *printed;

    getTypeOutputInfo(type, &output, &varlena);
    printed = type == DATEOID || type == TIMESTAMPOID || type == TIMESTAMPTZOID
                  ? pg_data_proxy_temporal_output(output, value)
                  : OidOutputFunctionCall(output, value);
    if (type == NUMERICOID) {
        check_numeric_bound(value, printed);
    }
    return printed;
}

/** Exact values travel as canonical strings, never JSON numbers. */
static void append_value(StringInfo json, Oid type, Datum value, bool isnull)
{
    if (isnull) {
        appendStringInfoString(json, "null");
        return;
    }
    escape_json(json, pg_data_proxy_bound_text(type, value));
}

/** Preserve array NULLs and empty arrays for PostgreSQL ANY/ALL three-valued semantics. */
static void append_bound(StringInfo json, const ExprState *expression, Datum value, bool isnull)
{
    const Oid type = exprType((Node *)expression->expr);
    const Oid element = get_element_type(type);
    bool first = true;
    ArrayIterator iterator;
    Datum item;
    bool null_item;

    if (!OidIsValid(element) || isnull) {
        append_value(json, type, value, isnull);
        return;
    }
    iterator = array_create_iterator(DatumGetArrayTypeP(value), 0, NULL);
    appendStringInfoChar(json, '[');
    while (array_iterate(iterator, &item, &null_item)) {
        if (!first) {
            appendStringInfoChar(json, ',');
        }
        append_value(json, element, item, null_item);
        first = false;
    }
    array_free_iterator(iterator);
    appendStringInfoChar(json, ']');
}

/** Bind a complete tree using the same leaf order that the planner records. */
static void append_predicate(StringInfo json, const List *leaf, ForeignScanState *node, const List *expressions)
{
    check_stack_depth();
    appendStringInfoChar(json, '{');
    if (IsA(linitial(leaf), Integer)) {
        static const char *const combines[] = {"and", "or", "not"};
        bool first = true;

        appendStringInfoString(json, "\"op\":");
        escape_json(json, combines[intVal(linitial(leaf))]);
        appendStringInfoString(json, ",\"args\":[");
        foreach_ptr(const List, child, (List *)lsecond(leaf))
        {
            if (!first) {
                appendStringInfoChar(json, ',');
            }
            append_predicate(json, child, node, expressions);
            first = false;
        }
        appendStringInfoChar(json, ']');
    } else {
        ExprState *expression = list_nth(expressions, intVal(lfourth(leaf)));
        bool isnull;
        const Datum value = ExecEvalExprSwitchContext(expression, node->ss.ps.ps_ExprContext, &isnull);

        appendStringInfoString(json, "\"column\":");
        escape_json(json, strVal(linitial(leaf)));
        appendStringInfoString(json, ",\"type\":");
        escape_json(json, strVal(lsecond(leaf)));
        appendStringInfoString(json, ",\"op\":");
        escape_json(json, strVal(lthird(leaf)));
        appendStringInfoString(json, ",\"value\":");
        append_bound(json, expression, value, isnull);
    }
    appendStringInfoChar(json, '}');
}

/** Serialize exact predicates after evaluating only their bound values as the caller. */
static void append_predicates(StringInfo json, const List *predicates, ForeignScanState *node, const List *expressions)
{
    bool first = true;

    appendStringInfoString(json, "\"predicates\":{\"exact\":[");
    foreach_ptr(const List, leaf, predicates)
    {
        if (!first) {
            appendStringInfoChar(json, ',');
        }
        append_predicate(json, leaf, node, expressions);
        first = false;
    }
    appendStringInfoString(json, "],\"hints\":[]}");
}

/** Ordering is a top-N instruction, not a promise of PostgreSQL pathkeys. */
static void append_order(StringInfo json, const List *order)
{
    bool first = true;

    appendStringInfoString(json, "\"order\":[");
    foreach_ptr(const List, key, order)
    {
        appendStringInfoString(json, first ? "{\"column\":" : ",{\"column\":");
        escape_json(json, strVal(linitial(key)));
        appendStringInfoString(json, ",\"type\":");
        escape_json(json, strVal(lsecond(key)));
        appendStringInfo(json, ",\"descending\":%s,\"nulls_first\":%s}", intVal(lthird(key)) ? "true" : "false",
                         intVal(lfourth(key)) ? "true" : "false");
        first = false;
    }
    appendStringInfoChar(json, ']');
}

/** Evaluate values in caller context before any privilege switch; rescans construct fresh ExprStates and values. */
Jsonb *pg_data_proxy_bind(ForeignScanState *node)
{
    const ForeignScan *scan = castNode(ForeignScan, node->ss.ps.plan);
    const List *metadata = scan->fdw_private;
    const List *expressions = ExecInitExprList(scan->fdw_exprs, &node->ss.ps);
    const List *predicates;
    const List *order;
    StringInfoData json;

    if (metadata == NIL) {
        return NULL;
    }
    predicates = list_nth(metadata, PROXY_PREDICATES);
    order = list_nth(metadata, PROXY_ORDER);
    initStringInfo(&json);
    appendStringInfoChar(&json, '{');
    if (predicates != NIL) {
        append_predicates(&json, predicates, node, expressions);
    }
    if (order != NIL) {
        if (predicates != NIL) {
            appendStringInfoChar(&json, ',');
        }
        append_order(&json, order);
    }
    if (list_nth(metadata, PROXY_LIMIT) != NIL) {
        if (predicates != NIL || order != NIL) {
            appendStringInfoChar(&json, ',');
        }
        appendStringInfoString(&json, "\"limit\":");
        escape_json(&json, strVal(linitial((List *)list_nth(metadata, PROXY_LIMIT))));
    }
    appendStringInfoChar(&json, '}');
    if (list_length(metadata) > PROXY_AGG_SPEC) {
        return DatumGetJsonbP(DirectFunctionCall2(
            jsonb_concat, DirectFunctionCall1(jsonb_in, CStringGetDatum(json.data)),
            DirectFunctionCall1(jsonb_in, CStringGetDatum(strVal(list_nth(metadata, PROXY_AGG_SPEC))))));
    }
    return DatumGetJsonbP(DirectFunctionCall1(jsonb_in, CStringGetDatum(json.data)));
}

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
