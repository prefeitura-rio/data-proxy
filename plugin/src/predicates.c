#include "postgres.h"
#include "predicates.h"
#include "wire.h"
#include "aggregates.h"
#include "catalog/namespace.h"
#include "catalog/pg_type_d.h"
#include "executor/executor.h"
#include "miscadmin.h"
#include "nodes/makefuncs.h"
#include "nodes/nodeFuncs.h"
#include "optimizer/restrictinfo.h"
#include "utils/array.h"
#include "utils/builtins.h"
#include "utils/fmgroids.h"
#include "utils/lsyscache.h"

/** Translate PostgreSQL scalar identifiers at the backend boundary. */
static ProxyType wire_type(Oid type)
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
    default:
        return PROXY_UNSUPPORTED;
    }
}

/** Map only known built-in integer and Boolean comparison functions. */
static const char *comparison(Oid function)
{
    switch (function) {
    case F_INT8EQ:
    case F_INT84EQ:
    case F_INT82EQ:
    case F_BOOLEQ:
        return "eq";

    case F_INT8NE:
    case F_INT84NE:
    case F_INT82NE:
    case F_BOOLNE:
        return "neq";

    case F_INT8LT:
    case F_INT84LT:
    case F_INT82LT:
        return "lt";

    case F_INT8LE:
    case F_INT84LE:
    case F_INT82LE:
        return "lte";

    case F_INT8GT:
    case F_INT84GT:
    case F_INT82GT:
        return "gt";

    case F_INT8GE:
    case F_INT84GE:
    case F_INT82GE:
        return "gte";

    default:
        return NULL;
    }
}

/** Require the exact catalog operator and compatible scalar operand types. */
static const char *scan_comparison(Oid oid, const Var *column, Oid value_type)
{
    const char *operator;
    char *name;

    operator = comparison(get_opcode(oid));
    if (!pg_data_proxy_comparison_supported(wire_type(column->vartype), pg_data_proxy_operator(operator),
                                            wire_type(value_type))) {
        return NULL;
    }

    name = get_opname(oid);
    if (name == NULL || oid != OpernameGetOprid(list_make2(makeString(pstrdup("pg_catalog")), makeString(name)),
                                                column->vartype, value_type)) {
        return NULL;
    }

    return operator;
}

/** Accept only supported columns of this scan, without casts or outer Vars. */
static bool scan_column(Node *node, Index relation)
{
    const Var *column;

    if (!IsA(node, Var)) {
        return false;
    }

    column = castNode(Var, node);

    return (Index)column->varno == relation && column->varlevelsup == 0 && column->varattno > 0 &&
           !OidIsValid(column->varcollid) && (column->vartype == INT8OID || column->vartype == BOOLOID);
}

/** One pushdown candidate: a scan column, a protocol operator and the value expression. */
typedef struct Candidate {
    Var *column;
    const char *operator;
    Expr *value;
} Candidate;

/** Accept a constant or an external parameter as the compared value. */
static bool bound_value(Node *node)
{
    return IsA(node, Const) || (IsA(node, Param) && ((Param *)node)->paramkind == PARAM_EXTERN);
}

/** Match a scan column compared with a bound value through a catalog operator. */
static bool plan_operation(const OpExpr *operation, const RelOptInfo *relation, Candidate *candidate)
{
    Node *left;
    Node *right;

    if (operation->opretset || operation->opresulttype != BOOLOID || OidIsValid(operation->inputcollid) ||
        OidIsValid(operation->opcollid) || list_length(operation->args) != 2) {
        return false;
    }

    left = linitial(operation->args);
    right = lsecond(operation->args);

    if (!scan_column(left, relation->relid) || !bound_value(right)) {
        return false;
    }

    candidate->column = castNode(Var, left);
    candidate->operator = scan_comparison(operation->opno, candidate->column, exprType(right));
    candidate->value = (Expr *)right;

    return candidate->operator != NULL;
}

/** Match a scan column compared with a bound array through ANY or ALL. */
static bool plan_array_operation(const ScalarArrayOpExpr *operation, const RelOptInfo *relation, Candidate *candidate)
{
    Node *left;
    Node *right;

    if (OidIsValid(operation->inputcollid) || list_length(operation->args) != 2) {
        return false;
    }

    left = linitial(operation->args);
    right = lsecond(operation->args);

    if (!scan_column(left, relation->relid) || !bound_value(right)) {
        return false;
    }

    candidate->column = castNode(Var, left);
    candidate->operator = scan_comparison(operation->opno, candidate->column, get_element_type(exprType(right)));
    candidate->value = (Expr *)right;

    if (candidate->operator == NULL) {
        return false;
    }

    if (operation->useOr && strcmp(candidate->operator, "eq") == 0) {
        candidate->operator = "eq_any";
        return true;
    }

    if (!operation->useOr && strcmp(candidate->operator, "neq") == 0) {
        candidate->operator = "neq_all";
        return true;
    }

    return false;
}

/** Match IS NULL and IS NOT NULL on a scan column. */
static bool plan_null_test(NullTest *test, const RelOptInfo *relation, Candidate *candidate)
{
    if (test->argisrow || !scan_column((Node *)test->arg, relation->relid)) {
        return false;
    }

    candidate->column = castNode(Var, test->arg);
    candidate->operator = test->nulltesttype == IS_NULL ? "is_null" : "is_not_null";
    candidate->value = (Expr *)makeNullConst(candidate->column->vartype, -1, InvalidOid);

    return true;
}

/** Classify one clause into a candidate, or report that it stays local. */
static bool plan_clause(Node *clause, const RelOptInfo *relation, Candidate *candidate)
{
    if (IsA(clause, OpExpr)) {
        return plan_operation(castNode(OpExpr, clause), relation, candidate);
    }

    if (IsA(clause, ScalarArrayOpExpr)) {
        return plan_array_operation(castNode(ScalarArrayOpExpr, clause), relation, candidate);
    }

    if (IsA(clause, NullTest)) {
        return plan_null_test(castNode(NullTest, clause), relation, candidate);
    }

    return false;
}

/** Classify independent conjunction terms while retaining all local quals. */
List *pg_data_proxy_plan_predicates(RelOptInfo *relation, Oid oid, List *clauses, List **values)
{
    List *predicates = NIL;
    ListCell *cell;

    *values = NIL;

    foreach (cell, clauses) {
        RestrictInfo *restriction = lfirst_node(RestrictInfo, cell);
        Candidate candidate;

        if (restriction->pseudoconstant || !restriction_is_securely_promotable(restriction, relation) ||
            !plan_clause((Node *)restriction->clause, relation, &candidate)) {
            continue;
        }

        predicates = lappend(
            predicates, list_make3(makeString(get_attname(oid, candidate.column->varattno, false)),
                                   makeString(pstrdup(candidate.operator)),
                                   makeString(pstrdup(candidate.column->vartype == INT8OID ? "bigint" : "boolean"))));
        *values = lappend(*values, candidate.value);
    }

    return predicates;
}

/** Copy one backend scalar or array element into a backend-free wire value. */
static ProxyAtom wire_value(const ExprState *expression, Datum datum, bool isnull)
{
    Oid type = exprType((Node *)expression->expr);
    Oid element = get_element_type(type);
    ProxyAtom value = {.is_null = isnull};

    if (isnull) {
        return value;
    }

    if (OidIsValid(element)) {
        type = element;
    }

    switch (wire_type(type)) {
    case PROXY_INT2:
        value.integer = DatumGetInt16(datum);
        break;
    case PROXY_INT4:
        value.integer = DatumGetInt32(datum);
        break;
    case PROXY_INT8:
        value.integer = DatumGetInt64(datum);
        break;
    case PROXY_BOOL:
        value.boolean = DatumGetBool(datum);
        break;
    case PROXY_UNSUPPORTED:
        elog(ERROR, "unsupported pg_data_proxy value type");
    }

    return value;
}

/** Map a planner metadata type name to its wire type. */
static ProxyType metadata_type(const char *name)
{
    if (strcmp(name, "star") == 0) {
        return PROXY_UNSUPPORTED;
    }

    return strcmp(name, "bigint") == 0 ? PROXY_INT8 : PROXY_BOOL;
}

/** Backend-free arrays that one request encodes. */
typedef struct WireRequest {
    ProxyPredicate *predicates;
    size_t count;
    ProxyOrder *order;
    size_t keys;
    ProxyGroup *groups;
    size_t group_count;
    ProxyAggregate *items;
    size_t item_count;
    bool aggregated;
} WireRequest;

/** Evaluate a bound array and copy its elements into the predicate. */
static void bind_array(const ExprState *expression, Datum datum, bool isnull, ProxyPredicate *predicate)
{
    ArrayType *array;
    ArrayIterator iterator;
    ProxyAtom *elements;
    Datum element;
    bool element_null;
    size_t position = 0;

    predicate->array_is_null = isnull;
    if (isnull) {
        return;
    }

    array = DatumGetArrayTypePCopy(datum);
    iterator = array_create_iterator(array, 0, NULL);
    predicate->count = (size_t)ArrayGetNItems(ARR_NDIM(array), ARR_DIMS(array));
    elements = palloc0_array(ProxyAtom, predicate->count);

    while (array_iterate(iterator, &element, &element_null)) {
        CHECK_FOR_INTERRUPTS();
        elements[position++] = wire_value(expression, element, element_null);
    }

    Assert(position == predicate->count);
    predicate->elements = elements;
    array_free_iterator(iterator);
    pfree(array);
}

/** Bind the current value of one planned predicate. */
static void bind_predicate(ForeignScanState *node, const List *metadata, ExprState *expression,
                           ProxyPredicate *predicate)
{
    bool isnull;
    Datum datum;

    predicate->column = strVal(linitial(metadata));
    predicate->operation = pg_data_proxy_operator(strVal(lsecond(metadata)));
    predicate->type = metadata_type(strVal(lthird(metadata)));

    if (predicate->operation == PROXY_IS_NULL || predicate->operation == PROXY_IS_NOT_NULL) {
        return;
    }

    datum = ExecEvalExprSwitchContext(expression, node->ss.ps.ps_ExprContext, &isnull);

    if (predicate->operation == PROXY_EQ_ANY || predicate->operation == PROXY_NEQ_ALL) {
        bind_array(expression, datum, isnull, predicate);
    } else {
        predicate->value = wire_value(expression, datum, isnull);
    }
}

/** Copy planned ordering keys into wire keys. */
static void bind_order(const List *ordering, ProxyOrder *order)
{
    const ListCell *cell;

    foreach (cell, ordering) {
        const List *metadata = lfirst(cell);
        ProxyOrder *key = &order[foreach_current_index(cell)];

        key->column = strVal(linitial(metadata));
        key->type = metadata_type(strVal(lsecond(metadata)));
        key->descending = strcmp(strVal(lthird(metadata)), "desc") == 0;
        key->nulls_first = strcmp(strVal(lfourth(metadata)), "first") == 0;
    }
}

/** Copy planned grouping keys into wire groups. */
static void bind_groups(const List *group_metadata, ProxyGroup *groups)
{
    const ListCell *cell;

    foreach (cell, group_metadata) {
        const List *metadata = lfirst(cell);
        ProxyGroup *group = &groups[foreach_current_index(cell)];

        group->column = strVal(linitial(metadata));
        group->type = metadata_type(strVal(lsecond(metadata)));
    }
}

/** Copy planned aggregate items into wire aggregates. */
static void bind_items(const List *item_metadata, ProxyAggregate *items)
{
    const ListCell *cell;

    foreach (cell, item_metadata) {
        const List *metadata = lfirst(cell);
        ProxyAggregate *item = &items[foreach_current_index(cell)];
        const char *column = strVal(lsecond(metadata));

        item->function = pg_data_proxy_aggregate(strVal(linitial(metadata)));
        item->column = *column == '\0' ? NULL : column;
        item->type = metadata_type(strVal(lthird(metadata)));
    }
}

/** Encode the request into the buffer, or measure it when the buffer is NULL. */
static size_t encode_request(const WireRequest *wire, char *json, size_t capacity)
{
    if (wire->aggregated) {
        return pg_data_proxy_aggregate_json(wire->predicates, wire->count, wire->groups, wire->group_count, wire->items,
                                            wire->item_count, json, capacity);
    }

    return pg_data_proxy_request_json(wire->predicates, wire->count, wire->order, wire->keys, json, capacity);
}

/** Release the arrays of a request and the element arrays of its predicates. */
static void free_request(const WireRequest *wire)
{
    for (size_t index = 0; index < wire->count; index++) {
        if (wire->predicates[index].elements != NULL) {
            pfree(wire->predicates[index].elements);
        }
    }

    pfree(wire->groups);
    pfree(wire->items);
    pfree(wire->predicates);
    pfree(wire->order);
}

/** Allocate the arrays of a request from the planned metadata. */
static WireRequest allocate_request(const List *predicates, const List *ordering, const List *groups, const List *items,
                                    bool aggregated)
{
    WireRequest wire = {.count = (size_t)list_length(predicates),
                        .keys = (size_t)list_length(ordering),
                        .group_count = (size_t)list_length(groups),
                        .item_count = (size_t)list_length(items),
                        .aggregated = aggregated};

    wire.predicates = palloc0_array(ProxyPredicate, wire.count);
    wire.order = palloc0_array(ProxyOrder, wire.keys);
    wire.groups = palloc0_array(ProxyGroup, wire.group_count);
    wire.items = palloc0_array(ProxyAggregate, wire.item_count);

    return wire;
}

/** Raise an internal error for a request that cannot be encoded. */
static pg_noreturn void request_failure(const char *message)
{
    elog(ERROR, "%s", message);
}

/** Let a cancelled query stop between encoding steps. */
static void allow_cancel(void)
{
    CHECK_FOR_INTERRUPTS();
}

/** Encode the request into palloc memory as a NUL-terminated string. */
static char *encode_json(const WireRequest *wire)
{
    size_t capacity = encode_request(wire, NULL, 0);
    char *json;

    if (capacity == 0) {
        request_failure("invalid pg_data_proxy request state");
    }

    allow_cancel();
    json = palloc(capacity);
    if (encode_request(wire, json, capacity) != capacity) {
        request_failure("pg_data_proxy request encoding failed");
    }

    return json;
}

/** Bind current values and encode them through the backend-free request
 * builder. */
Jsonb *pg_data_proxy_scan_request(ForeignScanState *node, const List *values)
{
    const List *private = ((ForeignScan *)node->ss.ps.plan)->fdw_private;
    List *predicates = linitial(private);
    const List *ordering = lsecond(private);
    const List *aggregate = list_length(private) > 2 ? lthird(private) : NIL;
    const List *group_metadata = aggregate == NIL ? NIL : list_nth(aggregate, PROXY_AGG_GROUPS);
    const List *item_metadata = aggregate == NIL ? NIL : list_nth(aggregate, PROXY_AGG_ITEMS);
    WireRequest wire = allocate_request(predicates, ordering, group_metadata, item_metadata, aggregate != NIL);
    const ListCell *cell;
    char *json;
    Jsonb *request;

    Assert(wire.count == (size_t)list_length(values));

    foreach (cell, predicates) {
        int index = foreach_current_index(cell);

        bind_predicate(node, lfirst(cell), list_nth(values, index), &wire.predicates[index]);
    }

    bind_order(ordering, wire.order);
    bind_groups(group_metadata, wire.groups);
    bind_items(item_metadata, wire.items);

    allow_cancel();
    json = encode_json(&wire);
    allow_cancel();
    request = DatumGetJsonbP(DirectFunctionCall1(jsonb_in, CStringGetDatum(json)));
    pfree(json);
    free_request(&wire);

    return request;
}
