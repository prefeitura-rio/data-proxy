#include "postgres.h"
#include "pg_data_proxy.h"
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
#include "utils/guc.h"
#include "utils/numeric.h"
#include "utils/pg_locale.h"
#include "utils/uuid.h"
#include "utils/date.h"
#include "utils/datetime.h"
#include "utils/timestamp.h"
#include "utils/typcache.h"
#include "access/stratnum.h"
#include "datatype/timestamp.h"
#include "common/int.h"
#include "catalog/pg_am_d.h"
#include "commands/defrem.h"
#include "catalog/pg_aggregate.h"
#include "optimizer/pathnode.h"
#include "optimizer/tlist.h"

/** Record why work on this relation stays in PostgreSQL, and return false for the caller. */
bool pg_data_proxy_reject(RelOptInfo *relation, ProxyReason reason)
{
    relation->fdw_private = bms_add_member(relation->fdw_private, (int)reason);

    return false;
}

/** Record the reason that a node is not a plain column or bound value: a function or operator, or another shape. */
bool pg_data_proxy_reject_node(RelOptInfo *relation, const Node *node)
{
    return pg_data_proxy_reject(relation, IsA(node, FuncExpr) || IsA(node, OpExpr) ? PROXY_REASON_FUNCTION
                                                                                   : PROXY_REASON_EXPRESSION);
}

/** Map a btree strategy to a protocol operator. Equality is the only strategy a negated operator may have. */
static ProxyOperator strategy_operator(int strategy)
{
    switch (strategy) {
    case BTLessStrategyNumber:
        return PROXY_LT;
    case BTLessEqualStrategyNumber:
        return PROXY_LTE;
    case BTEqualStrategyNumber:
        return PROXY_EQ;
    case BTGreaterEqualStrategyNumber:
        return PROXY_GTE;
    case BTGreaterStrategyNumber:
        return PROXY_GT;
    default:
        return PROXY_INVALID_OPERATOR;
    }
}

/** Classify an operator by its btree strategy in the default family of the column type. A <> takes the strategy of its
 * negator. An operator that a user created has an OID of FirstGenbkiObjectId or more and never passes. */
static ProxyOperator scan_comparison(Oid oid, const Var *column, Oid value_type)
{
    const TypeCacheEntry *entry = lookup_type_cache(column->vartype, TYPECACHE_BTREE_OPFAMILY);
    ProxyOperator operation;
    Oid negator;

    if (oid >= FirstGenbkiObjectId || !OidIsValid(entry->btree_opf)) {
        return PROXY_INVALID_OPERATOR;
    }

    operation = strategy_operator(get_op_opfamily_strategy(oid, entry->btree_opf));
    negator = get_negator(oid);

    if (operation == PROXY_INVALID_OPERATOR && OidIsValid(negator) &&
        get_op_opfamily_strategy(negator, entry->btree_opf) == BTEqualStrategyNumber) {
        operation = PROXY_NEQ;
    }

    return pg_data_proxy_comparison_supported(pg_data_proxy_wire_type(column->vartype), operation,
                                              pg_data_proxy_wire_type(value_type))
               ? operation
               : PROXY_INVALID_OPERATOR;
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

        return pg_data_proxy_const_fits(constant) || pg_data_proxy_reject(relation, PROXY_REASON_EXPRESSION);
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

/** Take the two arguments of a comparison: a scan column on the left and a bound value on the right. Fill the column
 * and the value of the candidate, and return the value node, or NULL when the pair stays local. */
static Node *bind_pair(const List *arguments, RelOptInfo *relation, Candidate *candidate)
{
    Node *left = linitial(arguments);
    Node *right = lsecond(arguments);

    if (!scan_column(left, relation) || !bound_value(right, relation)) {
        return NULL;
    }

    candidate->column = castNode(Var, left);
    candidate->value = (Expr *)right;

    return right;
}

/** Match a scan column compared with a bound value through a catalog operator. */
static bool plan_operation(const OpExpr *operation, RelOptInfo *relation, Candidate *candidate)
{
    const Node *value;

    if (operation->opretset || operation->opresulttype != BOOLOID || list_length(operation->args) != 2) {
        return pg_data_proxy_reject(relation, PROXY_REASON_FUNCTION);
    }

    value = bind_pair(operation->args, relation, candidate);
    if (value == NULL) {
        return false;
    }

    candidate->operation = scan_comparison(operation->opno, candidate->column, exprType(value));

    return (candidate->operation != PROXY_INVALID_OPERATOR || pg_data_proxy_reject(relation, PROXY_REASON_FUNCTION)) &&
           collation_ok(operation->inputcollid, relation, candidate->operation);
}

/** Match a scan column compared with a bound array through ANY or ALL. */
static bool plan_array_operation(const ScalarArrayOpExpr *operation, RelOptInfo *relation, Candidate *candidate)
{
    const Node *value;

    if (list_length(operation->args) != 2) {
        return pg_data_proxy_reject(relation, PROXY_REASON_EXPRESSION);
    }

    value = bind_pair(operation->args, relation, candidate);
    if (value == NULL) {
        return false;
    }

    candidate->operation = scan_comparison(operation->opno, candidate->column, get_element_type(exprType(value)));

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

/** Require a bare scan column with an identical callback output representation.
 */
static bool order_column(const Var *column, const RelOptInfo *relation, Oid oid, TupleDesc output)
{
    int position = 0;
    AttrNumber attnum;
    int index;

    if ((Index)column->varno != relation->relid || column->varlevelsup != 0 || column->varattno <= 0 ||
        !bms_is_empty(column->varnullingrels) || !pg_data_proxy_collation_exact(column->varcollid, true) ||
        !pg_data_proxy_column_type(column)) {
        return false;
    }

    for (attnum = 1; attnum < column->varattno; attnum++) {
        if (OidIsValid(get_atttype(oid, attnum))) {
            position++;
        }
    }

    for (index = 0; index < output->natts; index++) {
        Form_pg_attribute attribute = TupleDescAttr(output, index);

        if (attribute->attisdropped) {
            continue;
        }

        if (position-- == 0) {
            return attribute->atttypid == column->vartype &&
                   strcmp(NameStr(attribute->attname), get_attname(oid, column->varattno, false)) == 0;
        }
    }

    return false;
}

/** Report whether the key sorts the column type through the btree family of its default operator class. */
static bool order_family(const Var *column, const PathKey *key)
{
    Oid operator_class = GetDefaultOpClass(column->vartype, BTREE_AM_OID);

    return OidIsValid(operator_class) && key->pk_opfamily == get_opclass_family(operator_class);
}

/** Find the one scan column that represents the sort key, or NULL. */
static Var *order_member(const PathKey *key, const RelOptInfo *relation, Oid oid, TupleDesc output)
{

    foreach_node(EquivalenceMember, member, key->pk_eclass->ec_members)
    {
        Var *candidate;

        if (member->em_is_const || member->em_is_child || !IsA(member->em_expr, Var)) {
            continue;
        }

        candidate = castNode(Var, member->em_expr);
        if (member->em_datatype == candidate->vartype && order_column(candidate, relation, oid, output) &&
            order_family(candidate, key)) {
            return candidate;
        }
    }

    return NULL;
}

/** Accept the complete requested ordering or leave sorting in PostgreSQL. */
List *pg_data_proxy_order_keys(const PlannerInfo *root, RelOptInfo *relation, Oid oid, TupleDesc output)
{
    List *keys = NIL;

    if (relation->reloptkind != RELOPT_BASEREL) {
        return NIL;
    }

    foreach_ptr(const PathKey, key, root->query_pathkeys)
    {
        const EquivalenceClass *equivalence = key->pk_eclass;
        const Var *column;

        if (!pg_data_proxy_collation_exact(equivalence->ec_collation, true)) {
            pg_data_proxy_reject(relation, PROXY_REASON_COLLATION);
            return NIL;
        }

        if (equivalence->ec_has_volatile || (key->pk_cmptype != COMPARE_LT && key->pk_cmptype != COMPARE_GT)) {
            pg_data_proxy_reject(relation, PROXY_REASON_ORDERING_KEY);
            return NIL;
        }

        column = order_member(key, relation, oid, output);
        if (column == NULL) {
            pg_data_proxy_reject(relation, PROXY_REASON_ORDERING_KEY);
            return NIL;
        }

        keys = lappend(keys, list_make4(makeString(get_attname(oid, column->varattno, false)),
                                        pg_data_proxy_type_node(column->vartype),
                                        makeInteger(key->pk_cmptype == COMPARE_GT), makeInteger(key->pk_nulls_first)));
    }

    return keys;
}

/** Read a non-negative constant of a LIMIT or OFFSET clause. Return false for any other expression. */
static bool limit_constant(Node *node, int64 *value)
{
    const Const *constant;

    if (node == NULL || !IsA(node, Const)) {
        return false;
    }

    constant = castNode(Const, node);
    if (constant->constisnull || constant->consttype != INT8OID || DatumGetInt64(constant->constvalue) < 0) {
        return false;
    }

    *value = DatumGetInt64(constant->constvalue);
    return true;
}

/** Report whether the query is a plain LIMIT over one base relation, with no step that reads rows after the limit. */
static bool plain_limit(const PlannerInfo *root, RelOptInfo *relation)
{
    const Query *parse = root->parse;

    if (parse->limitCount == NULL) {
        return false;
    }

    if (bms_membership(root->all_baserels) == BMS_MULTIPLE) {
        return pg_data_proxy_reject(relation, PROXY_REASON_JOIN);
    }

    if (relation->reloptkind != RELOPT_BASEREL || parse->limitOption != LIMIT_OPTION_COUNT ||
        parse->groupClause != NIL || parse->hasAggs || parse->hasWindowFuncs || parse->hasTargetSRFs ||
        parse->distinctClause != NIL || parse->setOperations != NULL || parse->groupingSets != NIL) {
        return pg_data_proxy_reject(relation, PROXY_REASON_QUERY_SHAPE);
    }

    return true;
}

/** Report whether the pushed order keys contain the column. The key list is the one that ordered_path stored. */
static bool order_has_column(const List *order_keys, const char *column)
{
    foreach_ptr(const List, key, order_keys)
    {
        if (strcmp(strVal(linitial(key)), column) == 0) {
            return true;
        }
    }

    return false;
}

/** Return the number of rows to fetch, as a list of one decimal String, or NIL.
 * The reader may cut the rows only when PostgreSQL would cut the same rows afterwards. That needs a total order, so
 * the declared unique key must be among the pushed order keys, and every qualification must run in the reader, so no
 * local filter runs after the cut. PostgreSQL keeps its own Limit node and still applies the count and the offset. */
List *pg_data_proxy_fetch_limit(const PlannerInfo *root, RelOptInfo *relation, Oid oid, const List *order_keys,
                                bool all_pushed)
{
    const Query *parse = root->parse;
    const char *key;
    int64 count;
    int64 offset = 0;
    int64 fetch;

    if (!plain_limit(root, relation)) {
        return NIL;
    }

    if (!limit_constant(parse->limitCount, &count) ||
        (parse->limitOffset != NULL && !limit_constant(parse->limitOffset, &offset)) ||
        pg_add_s64_overflow(count, offset, &fetch)) {
        pg_data_proxy_reject(relation, PROXY_REASON_EXPRESSION);
        return NIL;
    }

    key = pg_data_proxy_unique_key(oid);
    if (key == NULL || order_keys == NIL || !order_has_column(order_keys, key)) {
        pg_data_proxy_reject(relation, PROXY_REASON_NO_UNIQUE_KEY);
        return NIL;
    }

    if (!all_pushed) {
        pg_data_proxy_reject(relation, PROXY_REASON_LOCAL_QUALIFICATION);
        return NIL;
    }

    return list_make1(makeString(psprintf(INT64_FORMAT, fetch)));
}
