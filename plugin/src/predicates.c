#include "postgres.h"
#include "predicates.h"
#include "plan.h"
#include "wire.h"
#include "aggregates.h"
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
#include "utils/numeric.h"
#include "utils/pg_locale.h"
#include "utils/uuid.h"
#include "utils/date.h"
#include "utils/datetime.h"
#include "utils/timestamp.h"
#include "datatype/timestamp.h"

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
    case F_TEXTEQ:
    case F_NUMERIC_EQ:
        return PROXY_EQ;

    case F_INT8NE:
    case F_INT84NE:
    case F_INT82NE:
    case F_BOOLNE:
    case F_UUID_NE:
    case F_DATE_NE:
    case F_TIMESTAMP_NE:
    case F_TIMESTAMPTZ_NE:
    case F_TEXTNE:
    case F_NUMERIC_NE:
        return PROXY_NEQ;

    case F_INT8LT:
    case F_INT84LT:
    case F_INT82LT:
    case F_DATE_LT:
    case F_TIMESTAMP_LT:
    case F_TIMESTAMPTZ_LT:
    case F_TEXT_LT:
    case F_NUMERIC_LT:
        return PROXY_LT;

    case F_INT8LE:
    case F_INT84LE:
    case F_INT82LE:
    case F_DATE_LE:
    case F_TIMESTAMP_LE:
    case F_TIMESTAMPTZ_LE:
    case F_TEXT_LE:
    case F_NUMERIC_LE:
        return PROXY_LTE;

    case F_INT8GT:
    case F_INT84GT:
    case F_INT82GT:
    case F_DATE_GT:
    case F_TIMESTAMP_GT:
    case F_TIMESTAMPTZ_GT:
    case F_TEXT_GT:
    case F_NUMERIC_GT:
        return PROXY_GT;

    case F_INT8GE:
    case F_INT84GE:
    case F_INT82GE:
    case F_DATE_GE:
    case F_TIMESTAMP_GE:
    case F_TIMESTAMPTZ_GE:
    case F_TEXT_GE:
    case F_NUMERIC_GE:
        return PROXY_GTE;

    default:
        return PROXY_INVALID_OPERATOR;
    }
}

/** Require a built-in operator and compatible scalar operand types. PostgreSQL gives every operator that initdb creates
 * an OID below FirstGenbkiObjectId, and every operator that a user creates a higher one, in any schema. So a user
 * operator never passes, also when its function is a built-in one. postgres_fdw uses the same rule. */
static ProxyOperator scan_comparison(Oid oid, const Var *column, Oid value_type)
{
    const ProxyOperator operation = comparison(get_opcode(oid));

    if (oid >= FirstGenbkiObjectId ||
        !pg_data_proxy_comparison_supported(pg_data_proxy_wire_type(column->vartype), operation,
                                            pg_data_proxy_wire_type(value_type))) {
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

    if (!pg_data_proxy_column_type(column)) {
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

/** Report whether a constant is a date, timestamp or timestamptz that has no text in the protocol: an infinity, or a
 * year outside 1 to 9999 AD. */
static bool temporal_unpushable(const Const *constant)
{
    struct pg_tm tm;
    fsec_t fsec;
    TemporalValue value;

    if (constant->constisnull) {
        return false;
    }

    value = (TemporalValue){.type = pg_data_proxy_wire_type(constant->consttype), .datum = constant->constvalue};

    return (value.type == PROXY_DATE || value.type == PROXY_TIMESTAMP || value.type == PROXY_TIMESTAMPTZ) &&
           !temporal_fields(&value, &tm, &fsec);
}

/** Write a numeric value as plain decimal text. Return false for NaN, an infinity or more than 18 digits. */
static bool numeric_text(Datum datum, char *output)
{
    const char *plain;
    int digits = 0;

    if (numeric_is_nan(DatumGetNumeric(datum)) || numeric_is_inf(DatumGetNumeric(datum))) {
        return false;
    }

    plain = DatumGetCString(DirectFunctionCall1(numeric_out, datum));
    for (const char *cursor = plain; *cursor != '\0'; cursor++) {
        digits += (*cursor >= '0' && *cursor <= '9') ? 1 : 0;
    }

    if (digits > PROXY_NUMERIC_DIGITS || strlen(plain) >= PROXY_TEXT_CAPACITY) {
        return false;
    }

    memcpy(output, plain, strlen(plain) + 1);
    return true;
}

/** Write a text or numeric value as the text of the protocol. Return false when the protocol cannot carry it: a text
 * of 256 bytes or more, or a numeric that numeric_text refuses. */
static bool value_text(ProxyType type, char *output, Datum datum)
{
    const char *plain;

    if (type == PROXY_NUMERIC) {
        return numeric_text(datum, output);
    }

    plain = text_to_cstring(DatumGetTextPP(datum));
    if (strlen(plain) >= PROXY_TEXT_CAPACITY) {
        return false;
    }

    memcpy(output, plain, strlen(plain) + 1);
    return true;
}

/** Report whether a constant, or every member of a constant array, fits the protocol. */
static bool const_fits(const Const *constant)
{
    const Oid element = get_element_type(constant->consttype);
    const ProxyType wire = pg_data_proxy_wire_type(OidIsValid(element) ? element : constant->consttype);
    char scratch[PROXY_TEXT_CAPACITY];
    ArrayIterator iterator;
    Datum item;
    bool item_null;
    bool fits = true;

    if (constant->constisnull || (wire != PROXY_TEXT && wire != PROXY_NUMERIC)) {
        return true;
    }

    if (!OidIsValid(element)) {
        return value_text(wire, scratch, constant->constvalue);
    }

    iterator = array_create_iterator(DatumGetArrayTypeP(constant->constvalue), 0, NULL);
    while (fits && array_iterate(iterator, &item, &item_null)) {
        fits = item_null || value_text(wire, scratch, item);
    }

    array_free_iterator(iterator);
    return fits;
}

/** Report whether an expression is fixed for the whole scan: it holds no column, no subplan and no volatile call, so
 * the scan evaluates it once, when it starts. A stable function of a policy is such an expression. */
static bool scan_constant(Node *node)
{
    return !contain_var_clause(node) && !contain_subplans(node) && !contain_volatile_functions(node);
}

/** Accept a constant, an external parameter or an expression that is fixed for the scan as the compared value.
 * A constant that the protocol cannot carry keeps the predicate local. A parameter or an expression that it cannot
 * carry raises an error when the scan starts. */
static bool bound_value(Node *node, RelOptInfo *relation)
{
    if (IsA(node, Const)) {
        const Const *constant = castNode(Const, node);

        return (!temporal_unpushable(constant) && const_fits(constant)) ||
               pg_data_proxy_reject(relation, PROXY_REASON_EXPRESSION);
    }

    if (IsA(node, Param) && ((Param *)node)->paramkind == PARAM_EXTERN) {
        return true;
    }

    if (scan_constant(node) && !IsA(node, Param)) {
        return true;
    }

    return pg_data_proxy_reject_node(relation, node);
}

/** Require that the collation of a comparison gives the same result in DuckDB. A range comparison needs a byte
 * collation, and equality needs a deterministic one. */
static bool collation_ok(Oid collation, RelOptInfo *relation, ProxyOperator operation)
{
    const bool range = operation >= PROXY_LT && operation <= PROXY_GTE;

    return pg_data_proxy_collation_exact(collation, range) || pg_data_proxy_reject(relation, PROXY_REASON_COLLATION);
}

/** Match a scan column compared with a bound value through a catalog operator. */
static bool plan_operation(const OpExpr *operation, RelOptInfo *relation, Candidate *candidate)
{
    Node *left;
    Node *right;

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

    return (candidate->operation != PROXY_INVALID_OPERATOR || pg_data_proxy_reject(relation, PROXY_REASON_FUNCTION)) &&
           collation_ok(operation->inputcollid, relation, candidate->operation);
}

/** Match a scan column compared with a bound array through ANY or ALL. */
static bool plan_array_operation(const ScalarArrayOpExpr *operation, RelOptInfo *relation, Candidate *candidate)
{
    Node *left;
    Node *right;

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
        return collation_ok(operation->inputcollid, relation, candidate->operation);
    }

    if (!operation->useOr && candidate->operation == PROXY_NEQ) {
        candidate->operation = PROXY_NEQ_ALL;
        return collation_ok(operation->inputcollid, relation, candidate->operation);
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

/** Match IS DISTINCT FROM. PostgreSQL builds it on the equality operator, so only an equality can become it. */
static bool plan_distinct(const DistinctExpr *operation, RelOptInfo *relation, Candidate *candidate)
{
    if (!plan_operation(operation, relation, candidate)) {
        return false;
    }

    if (candidate->operation != PROXY_EQ) {
        return pg_data_proxy_reject(relation, PROXY_REASON_FUNCTION);
    }

    candidate->operation = PROXY_DISTINCT;
    return true;
}

/** Classify one clause into a candidate, or report that it stays local. */
static bool plan_clause(Node *clause, RelOptInfo *relation, Candidate *candidate)
{
    if (IsA(clause, OpExpr)) {
        return plan_operation(castNode(OpExpr, clause), relation, candidate);
    }

    if (IsA(clause, DistinctExpr)) {
        return plan_distinct(castNode(DistinctExpr, clause), relation, candidate);
    }

    if (IsA(clause, ScalarArrayOpExpr)) {
        return plan_array_operation(castNode(ScalarArrayOpExpr, clause), relation, candidate);
    }

    if (IsA(clause, NullTest)) {
        return plan_null_test(castNode(NullTest, clause), relation, candidate);
    }

    return pg_data_proxy_reject_node(relation, clause);
}

/** What the planner of a predicate tree carries from node to node. */
typedef struct TreePlan {
    RelOptInfo *relation;
    Oid table;
    List *values;
} TreePlan;

static bool plan_node(Node *clause, TreePlan *plan, size_t depth, List **node);

/** Plan AND, OR and NOT. The node is a list that starts with the combinator, then one child node for each argument.
 * One child that stays local keeps the whole node local, because a pushed OR must never omit a branch. */
static bool plan_tree(const BoolExpr *expression, TreePlan *plan, size_t depth, List **node)
{
    static const ProxyCombine combines[] = {[AND_EXPR] = PROXY_AND, [OR_EXPR] = PROXY_OR, [NOT_EXPR] = PROXY_NOT};
    List *children = list_make1(makeInteger((int)combines[expression->boolop]));

    foreach_ptr(Node, argument, expression->args)
    {
        List *child;

        if (!plan_node(argument, plan, depth + 1, &child)) {
            return false;
        }

        children = lappend(children, child);
    }

    *node = children;
    return true;
}

/** Plan one node of a predicate tree. A leaf is a list of column name, operator and type. The values of the leaves
 * collect in the order of a depth-first walk, and the binder reads them in the same order. A node that fails leaves
 * no value behind, so the values always match the nodes that the planner keeps. */
static bool plan_node(Node *clause, TreePlan *plan, size_t depth, List **node)
{
    Candidate candidate = {0};
    const int mark = list_length(plan->values);
    bool planned;

    check_stack_depth();

    if (depth > PROXY_TREE_DEPTH) {
        return pg_data_proxy_reject(plan->relation, PROXY_REASON_EXPRESSION);
    }

    if (IsA(clause, BoolExpr)) {
        planned = plan_tree(castNode(BoolExpr, clause), plan, depth, node);
    } else if (plan_clause(clause, plan->relation, &candidate) && candidate.column != NULL) {
        *node = list_make3(makeString(get_attname(plan->table, candidate.column->varattno, false)),
                           makeInteger((int)candidate.operation), pg_data_proxy_type_node(candidate.column->vartype));
        plan->values = lappend(plan->values, candidate.value);
        planned = true;
    } else {
        planned = false;
    }

    if (!planned) {
        plan->values = list_truncate(plan->values, mark);
    }

    return planned;
}

/** Classify independent conjunction terms while retaining all local quals. */
List *pg_data_proxy_plan_predicates(RelOptInfo *relation, Oid oid, List *clauses, List **values)
{
    List *predicates = NIL;
    TreePlan plan = {.relation = relation, .table = oid};

    foreach_node(RestrictInfo, restriction, clauses)
    {
        List *node;

        if (restriction->pseudoconstant) {
            pg_data_proxy_reject(relation, PROXY_REASON_EXPRESSION);
            continue;
        }

        if (!restriction_is_securely_promotable(restriction, relation)) {
            pg_data_proxy_reject(relation, PROXY_REASON_UNSAFE_QUALIFICATION);
            continue;
        }

        if (plan_node((Node *)restriction->clause, &plan, 1, &node)) {
            predicates = lappend(predicates, node);
        }
    }

    *values = plan.values;

    return predicates;
}

/** Write a date, a timestamp or a timestamptz as the canonical ISO text of the protocol. PostgreSQL decodes the value,
 * in UTC for a timestamptz, so the session zone and DateStyle do not change the text. */
static void temporal_text(const TemporalValue *value, char *buffer)
{
    struct pg_tm tm;
    fsec_t fsec;

    if (!temporal_fields(value, &tm, &fsec)) {
        ereport(ERROR, (errcode(ERRCODE_DATETIME_VALUE_OUT_OF_RANGE),
                        errmsg("an infinite date or timestamp, or a year outside 1 to 9999, cannot be pushed to the "
                               "reader")));
    }

    if (value->type == PROXY_DATE) {
        snprintf(buffer, PROXY_TEXT_CAPACITY, "%04d-%02d-%02d", tm.tm_year, tm.tm_mon, tm.tm_mday);
        return;
    }

    snprintf(buffer, PROXY_TEXT_CAPACITY, "%04d-%02d-%02dT%02d:%02d:%02d.%06d%s", tm.tm_year, tm.tm_mon, tm.tm_mday,
             tm.tm_hour, tm.tm_min, tm.tm_sec, (int)fsec, value->type == PROXY_TIMESTAMPTZ ? "Z" : "");
}

/** Write a text or numeric parameter, or raise an error when the protocol cannot carry it. */
static void pushed_text(ProxyType type, char *output, Datum datum)
{
    if (!value_text(type, output, datum)) {
        ereport(ERROR, (errcode(ERRCODE_STRING_DATA_RIGHT_TRUNCATION),
                        errmsg("a text or numeric value cannot be pushed to the reader"),
                        errdetail("A text value holds at most %d bytes. A numeric value holds at most %d digits, "
                                  "and no NaN or infinity.",
                                  PROXY_TEXT_CAPACITY - 1, PROXY_NUMERIC_DIGITS)));
    }
}

/** Write a uuid as its canonical lowercase text, in the 8-4-4-4-12 form, with the output function of PostgreSQL. */
static void uuid_text(Datum datum, char *buffer)
{
    const char *plain = DatumGetCString(DirectFunctionCall1(uuid_out, datum));

    Assert(strlen(plain) < PROXY_TEXT_CAPACITY);
    memcpy(buffer, plain, strlen(plain) + 1);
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

    switch (pg_data_proxy_wire_type(type)) {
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
        uuid_text(datum, value.text);
        break;
    case PROXY_DATE:
    case PROXY_TIMESTAMP:
    case PROXY_TIMESTAMPTZ:
        temporal_text(&(TemporalValue){.type = pg_data_proxy_wire_type(type), .datum = datum}, value.text);
        break;
    case PROXY_TEXT:
    case PROXY_NUMERIC:
        pushed_text(pg_data_proxy_wire_type(type), value.text, datum);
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
    bool limited;
    int64_t fetch;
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

/** Bind one planned node and its children. A leaf takes the next value of the walk. */
static void bind_node(ForeignScanState *node, const List *metadata, const List *values, int *cursor,
                      ProxyPredicate *predicate)
{
    if (IsA(linitial(metadata), Integer)) {
        const int count = list_length(metadata) - 1;

        Assert(count > 0);
        predicate->combine = (ProxyCombine)intVal(linitial(metadata));
        predicate->child_count = (size_t)count;
        predicate->children = palloc0_array(ProxyPredicate, (size_t)count);

        for (int index = 0; index < count; index++) {
            bind_node(node, list_nth(metadata, index + 1), values, cursor, &predicate->children[index]);
        }

        return;
    }

    bind_predicate(node, metadata, list_nth(values, (*cursor)++), predicate);
}

/** Copy planned ordering keys into wire keys. */
static void bind_order(const List *ordering, ProxyOrder *order)
{

    foreach_ptr(const List, metadata, ordering)
    {
        ProxyOrder *key = &order[foreach_current_index(metadata)];

        key->column = strVal(linitial(metadata));
        key->type = (ProxyType)intVal(lsecond(metadata));
        key->descending = intVal(lthird(metadata)) != 0;
        key->nulls_first = intVal(lfourth(metadata)) != 0;
    }
}

/** Copy planned grouping keys into wire groups. */
static void bind_groups(const List *group_metadata, ProxyGroup *groups)
{

    foreach_ptr(const List, metadata, group_metadata)
    {
        ProxyGroup *group = &groups[foreach_current_index(metadata)];

        group->column = strVal(linitial(metadata));
        group->type = (ProxyType)intVal(lsecond(metadata));
    }
}

/** Copy planned aggregate items into wire aggregates. */
static void bind_items(const List *item_metadata, ProxyAggregate *items)
{

    foreach_ptr(const List, metadata, item_metadata)
    {
        ProxyAggregate *item = &items[foreach_current_index(metadata)];
        const char *column = strVal(lsecond(metadata));

        item->function = (ProxyAggregateKind)intVal(linitial(metadata));
        item->column = *column == '\0' ? NULL : column;
        item->type = (ProxyType)intVal(lthird(metadata));
    }
}

/** Build the request as jsonb: an aggregate request, or a scan request with an optional limit. */
static Jsonb *build_request(const WireRequest *wire)
{
    if (wire->aggregated) {
        return pg_data_proxy_aggregate_jsonb(wire->predicates, wire->count, wire->groups, wire->group_count,
                                             wire->items, wire->item_count);
    }

    return pg_data_proxy_request_jsonb(wire->predicates, wire->count, wire->order, wire->keys,
                                       wire->limited ? &wire->fetch : NULL);
}

/** Release the children and the element array of one predicate node. */
static void free_predicate(const ProxyPredicate *predicate)
{
    for (size_t index = 0; index < predicate->child_count; index++) {
        free_predicate(&predicate->children[index]);
    }

    if (predicate->children != NULL) {
        pfree(predicate->children);
    }

    if (predicate->elements != NULL) {
        pfree(predicate->elements);
    }
}

/** Release the arrays of a request and the arrays of its predicates. */
static void free_request(const WireRequest *wire)
{
    for (size_t index = 0; index < wire->count; index++) {
        free_predicate(&wire->predicates[index]);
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

/** Bind current values and build the request through the backend-free request builder. */
Jsonb *pg_data_proxy_scan_request(ForeignScanState *node, const List *values)
{
    const List *private = ((ForeignScan *)node->ss.ps.plan)->fdw_private;
    List *predicates = list_nth(private, PROXY_PLAN_PREDICATES);
    const List *ordering = list_nth(private, PROXY_PLAN_ORDERING);
    const List *aggregate = list_nth(private, PROXY_PLAN_AGGREGATE);
    const List *fetch = list_nth(private, PROXY_PLAN_LIMIT);
    const List *group_metadata = aggregate == NIL ? NIL : list_nth(aggregate, PROXY_AGG_GROUPS);
    const List *item_metadata = aggregate == NIL ? NIL : list_nth(aggregate, PROXY_AGG_ITEMS);
    WireRequest wire = allocate_request(predicates, ordering, group_metadata, item_metadata, aggregate != NIL);
    int cursor = 0;
    Jsonb *request;

    if (fetch != NIL) {
        wire.limited = true;
        wire.fetch = pg_strtoint64(strVal(linitial(fetch)));
    }

    foreach_ptr(const List, planned, predicates)
    {
        bind_node(node, planned, values, &cursor, &wire.predicates[foreach_current_index(planned)]);
    }

    Assert(cursor == list_length(values));

    bind_order(ordering, wire.order);
    bind_groups(group_metadata, wire.groups);
    bind_items(item_metadata, wire.items);

    CHECK_FOR_INTERRUPTS();
    request = build_request(&wire);
    free_request(&wire);

    return request;
}
