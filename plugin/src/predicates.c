#include "postgres.h"
#include "predicates.h"
#include "plan.h"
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
#include "utils/uuid.h"
#include "utils/date.h"
#include "utils/datetime.h"
#include "utils/timestamp.h"
#include "datatype/timestamp.h"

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
    case UUIDOID:
        return PROXY_UUID;
    case DATEOID:
        return PROXY_DATE;
    case TIMESTAMPOID:
        return PROXY_TIMESTAMP;
    case TIMESTAMPTZOID:
        return PROXY_TIMESTAMPTZ;
    default:
        return PROXY_UNSUPPORTED;
    }
}

/** Report whether a column of this type may appear in a pushed predicate, ordering or grouping: bigint, boolean and
 * uuid. */
bool pg_data_proxy_column_type(Oid type)
{
    const ProxyType wire = wire_type(type);

    return wire == PROXY_INT8 || wire == PROXY_BOOL || wire == PROXY_UUID || wire == PROXY_DATE ||
           wire == PROXY_TIMESTAMP || wire == PROXY_TIMESTAMPTZ;
}

/** Store a column type in planner metadata as the integer of its wire type. */
Integer *pg_data_proxy_type_node(Oid type)
{
    const ProxyType wire = wire_type(type);

    return makeInteger((int)wire);
}

/** Record why work on this relation stays in PostgreSQL, and return false for the caller. */
bool pg_data_proxy_reject(RelOptInfo *relation, ProxyReason reason)
{
    relation->fdw_private = list_append_unique_int(relation->fdw_private, (int)reason);

    return false;
}

/** Record the reason that a node is not a plain column or bound value: a function or operator, or another shape. */
bool pg_data_proxy_reject_node(RelOptInfo *relation, const Node *node)
{
    return pg_data_proxy_reject(relation, IsA(node, FuncExpr) || IsA(node, OpExpr) ? PROXY_REASON_FUNCTION
                                                                                   : PROXY_REASON_EXPRESSION);
}

/** Map only known built-in integer and Boolean comparison functions. */
static ProxyOperator comparison(Oid function)
{
    switch (function) {
    case F_INT8EQ:
    case F_INT84EQ:
    case F_INT82EQ:
    case F_BOOLEQ:
    case F_UUID_EQ:
    case F_DATE_EQ:
    case F_TIMESTAMP_EQ:
    case F_TIMESTAMPTZ_EQ:
        return PROXY_EQ;

    case F_INT8NE:
    case F_INT84NE:
    case F_INT82NE:
    case F_BOOLNE:
    case F_UUID_NE:
    case F_DATE_NE:
    case F_TIMESTAMP_NE:
    case F_TIMESTAMPTZ_NE:
        return PROXY_NEQ;

    case F_INT8LT:
    case F_INT84LT:
    case F_INT82LT:
    case F_DATE_LT:
    case F_TIMESTAMP_LT:
    case F_TIMESTAMPTZ_LT:
        return PROXY_LT;

    case F_INT8LE:
    case F_INT84LE:
    case F_INT82LE:
    case F_DATE_LE:
    case F_TIMESTAMP_LE:
    case F_TIMESTAMPTZ_LE:
        return PROXY_LTE;

    case F_INT8GT:
    case F_INT84GT:
    case F_INT82GT:
    case F_DATE_GT:
    case F_TIMESTAMP_GT:
    case F_TIMESTAMPTZ_GT:
        return PROXY_GT;

    case F_INT8GE:
    case F_INT84GE:
    case F_INT82GE:
    case F_DATE_GE:
    case F_TIMESTAMP_GE:
    case F_TIMESTAMPTZ_GE:
        return PROXY_GTE;

    default:
        return PROXY_INVALID_OPERATOR;
    }
}

/** Require the exact catalog operator and compatible scalar operand types. */
static ProxyOperator scan_comparison(Oid oid, const Var *column, Oid value_type)
{
    ProxyOperator operation = comparison(get_opcode(oid));
    char *name;

    if (!pg_data_proxy_comparison_supported(wire_type(column->vartype), operation, wire_type(value_type))) {
        return PROXY_INVALID_OPERATOR;
    }

    name = get_opname(oid);
    if (name == NULL || oid != OpernameGetOprid(list_make2(makeString(pstrdup("pg_catalog")), makeString(name)),
                                                column->vartype, value_type)) {
        return PROXY_INVALID_OPERATOR;
    }

    return operation;
}

/** Accept only supported columns of this scan, without casts or outer Vars. */
static bool scan_column(Node *node, RelOptInfo *relation)
{
    const Var *column;

    if (!IsA(node, Var)) {
        return pg_data_proxy_reject_node(relation, node);
    }

    column = castNode(Var, node);
    if ((Index)column->varno != relation->relid || column->varlevelsup != 0 || column->varattno <= 0) {
        return pg_data_proxy_reject(relation, PROXY_REASON_EXPRESSION);
    }

    if (OidIsValid(column->varcollid)) {
        return pg_data_proxy_reject(relation, PROXY_REASON_COLLATION);
    }

    if (!pg_data_proxy_column_type(column->vartype)) {
        return pg_data_proxy_reject(relation, PROXY_REASON_TYPE);
    }

    return true;
}

/** One pushdown candidate: a scan column, a protocol operator and the value expression. */
typedef struct Candidate {
    Var *column;
    ProxyOperator operation;
    Expr *value;
} Candidate;

/** Report whether a constant is an infinite date, timestamp or timestamptz, which has no ISO text in the protocol. */
static bool temporal_infinite(const Const *constant)
{
    if (constant->constisnull) {
        return false;
    }

    switch (constant->consttype) {
    case DATEOID:
        return DATE_NOT_FINITE(DatumGetDateADT(constant->constvalue));
    case TIMESTAMPOID:
    case TIMESTAMPTZOID:
        return TIMESTAMP_NOT_FINITE(DatumGetTimestamp(constant->constvalue));
    default:
        return false;
    }
}

/** Accept a constant or an external parameter as the compared value. */
static bool bound_value(Node *node, RelOptInfo *relation)
{
    if (IsA(node, Const)) {
        return !temporal_infinite(castNode(Const, node)) || pg_data_proxy_reject(relation, PROXY_REASON_EXPRESSION);
    }

    if (IsA(node, Param) && ((Param *)node)->paramkind == PARAM_EXTERN) {
        return true;
    }

    return pg_data_proxy_reject_node(relation, node);
}

/** Match a scan column compared with a bound value through a catalog operator. */
static bool plan_operation(const OpExpr *operation, RelOptInfo *relation, Candidate *candidate)
{
    Node *left;
    Node *right;

    if (OidIsValid(operation->inputcollid) || OidIsValid(operation->opcollid)) {
        return pg_data_proxy_reject(relation, PROXY_REASON_COLLATION);
    }

    if (operation->opretset || operation->opresulttype != BOOLOID || list_length(operation->args) != 2) {
        return pg_data_proxy_reject(relation, PROXY_REASON_FUNCTION);
    }

    left = linitial(operation->args);
    right = lsecond(operation->args);

    if (!scan_column(left, relation) || !bound_value(right, relation)) {
        return false;
    }

    candidate->column = castNode(Var, left);
    candidate->operation = scan_comparison(operation->opno, candidate->column, exprType(right));
    candidate->value = (Expr *)right;

    return candidate->operation != PROXY_INVALID_OPERATOR || pg_data_proxy_reject(relation, PROXY_REASON_FUNCTION);
}

/** Match a scan column compared with a bound array through ANY or ALL. */
static bool plan_array_operation(const ScalarArrayOpExpr *operation, RelOptInfo *relation, Candidate *candidate)
{
    Node *left;
    Node *right;

    if (OidIsValid(operation->inputcollid)) {
        return pg_data_proxy_reject(relation, PROXY_REASON_COLLATION);
    }

    if (list_length(operation->args) != 2) {
        return pg_data_proxy_reject(relation, PROXY_REASON_EXPRESSION);
    }

    left = linitial(operation->args);
    right = lsecond(operation->args);

    if (!scan_column(left, relation) || !bound_value(right, relation)) {
        return false;
    }

    candidate->column = castNode(Var, left);
    candidate->operation = scan_comparison(operation->opno, candidate->column, get_element_type(exprType(right)));
    candidate->value = (Expr *)right;

    if (operation->useOr && candidate->operation == PROXY_EQ) {
        candidate->operation = PROXY_EQ_ANY;
        return true;
    }

    if (!operation->useOr && candidate->operation == PROXY_NEQ) {
        candidate->operation = PROXY_NEQ_ALL;
        return true;
    }

    return pg_data_proxy_reject(relation, PROXY_REASON_FUNCTION);
}

/** Match IS NULL and IS NOT NULL on a scan column. */
static bool plan_null_test(NullTest *test, RelOptInfo *relation, Candidate *candidate)
{
    if (test->argisrow) {
        return pg_data_proxy_reject(relation, PROXY_REASON_EXPRESSION);
    }

    if (!scan_column((Node *)test->arg, relation)) {
        return false;
    }

    candidate->column = castNode(Var, test->arg);
    candidate->operation = test->nulltesttype == IS_NULL ? PROXY_IS_NULL : PROXY_IS_NOT_NULL;
    candidate->value = (Expr *)makeNullConst(candidate->column->vartype, -1, InvalidOid);

    return true;
}

/** Classify one clause into a candidate, or report that it stays local. */
static bool plan_clause(Node *clause, RelOptInfo *relation, Candidate *candidate)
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

    return pg_data_proxy_reject_node(relation, clause);
}

/** Classify independent conjunction terms while retaining all local quals. */
List *pg_data_proxy_plan_predicates(RelOptInfo *relation, Oid oid, List *clauses, List **values)
{
    List *predicates = NIL;
    ListCell *cell;

    *values = NIL;

    foreach (cell, clauses) {
        RestrictInfo *restriction = lfirst_node(RestrictInfo, cell);
        Candidate candidate = {0};

        if (restriction->pseudoconstant) {
            pg_data_proxy_reject(relation, PROXY_REASON_EXPRESSION);
            continue;
        }

        if (!restriction_is_securely_promotable(restriction, relation)) {
            pg_data_proxy_reject(relation, PROXY_REASON_UNSAFE_QUALIFICATION);
            continue;
        }

        if (!plan_clause((Node *)restriction->clause, relation, &candidate)) {
            continue;
        }

        predicates = lappend(predicates, list_make3(makeString(get_attname(oid, candidate.column->varattno, false)),
                                                    makeInteger((int)candidate.operation),
                                                    pg_data_proxy_type_node(candidate.column->vartype)));
        *values = lappend(*values, candidate.value);
    }

    return predicates;
}

/** Write a date, a timestamp or a timestamptz as the canonical ISO text of the protocol. PostgreSQL decodes the value,
 * in UTC for a timestamptz, so the session zone and DateStyle do not change the text. */
static void temporal_text(ProxyType type, Datum datum, char *text)
{
    struct pg_tm tm;
    fsec_t fsec = 0;
    int failed = 0;

    if (type == PROXY_DATE && !DATE_NOT_FINITE(DatumGetDateADT(datum))) {
        j2date(DatumGetDateADT(datum) + POSTGRES_EPOCH_JDATE, &tm.tm_year, &tm.tm_mon, &tm.tm_mday);
        snprintf(text, PROXY_TEMPORAL_CAPACITY, "%04d-%02d-%02d", tm.tm_year, tm.tm_mon, tm.tm_mday);
        return;
    }

    if (type != PROXY_DATE && !TIMESTAMP_NOT_FINITE(DatumGetTimestamp(datum))) {
        failed = timestamp2tm(DatumGetTimestamp(datum), NULL, &tm, &fsec, NULL, NULL);
    } else {
        failed = 1;
    }

    if (failed != 0) {
        ereport(ERROR, (errcode(ERRCODE_DATETIME_VALUE_OUT_OF_RANGE),
                        errmsg("an infinite or out-of-range date or timestamp cannot be pushed to the reader")));
    }

    snprintf(text, PROXY_TEMPORAL_CAPACITY, "%04d-%02d-%02dT%02d:%02d:%02d.%06d%s", tm.tm_year, tm.tm_mon, tm.tm_mday,
             tm.tm_hour, tm.tm_min, tm.tm_sec, (int)fsec, type == PROXY_TIMESTAMPTZ ? "Z" : "");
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
    case PROXY_UUID:
        memcpy(value.uuid, DatumGetUUIDP(datum)->data, PROXY_UUID_BYTES);
        break;
    case PROXY_DATE:
    case PROXY_TIMESTAMP:
    case PROXY_TIMESTAMPTZ:
        temporal_text(wire_type(type), datum, value.temporal);
        break;
    case PROXY_UNSUPPORTED:
        elog(ERROR, "unsupported pg_data_proxy value type");
    }

    return value;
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
    predicate->operation = (ProxyOperator)intVal(lsecond(metadata));
    predicate->type = (ProxyType)intVal(lthird(metadata));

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
        key->type = (ProxyType)intVal(lsecond(metadata));
        key->descending = intVal(lthird(metadata)) != 0;
        key->nulls_first = intVal(lfourth(metadata)) != 0;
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
        group->type = (ProxyType)intVal(lsecond(metadata));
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

        item->function = (ProxyAggregateKind)intVal(linitial(metadata));
        item->column = *column == '\0' ? NULL : column;
        item->type = (ProxyType)intVal(lthird(metadata));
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
    List *predicates = list_nth(private, PROXY_PLAN_PREDICATES);
    const List *ordering = list_nth(private, PROXY_PLAN_ORDERING);
    const List *aggregate = list_nth(private, PROXY_PLAN_AGGREGATE);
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
