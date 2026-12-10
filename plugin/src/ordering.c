#include "postgres.h"
#include "ordering.h"
#include "predicates.h"
#include "access/stratnum.h"
#include "common/int.h"
#include "options.h"
#include "plan.h"
#include "catalog/pg_am_d.h"
#include "commands/defrem.h"
#include "catalog/pg_type_d.h"
#include "nodes/makefuncs.h"
#include "utils/lsyscache.h"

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
    ListCell *member_cell;

    foreach (member_cell, key->pk_eclass->ec_members) {
        EquivalenceMember *member = lfirst_node(EquivalenceMember, member_cell);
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
    ListCell *cell;

    if (relation->reloptkind != RELOPT_BASEREL) {
        return NIL;
    }

    foreach (cell, root->query_pathkeys) {
        const PathKey *key = lfirst_node(PathKey, cell);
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
    const ListCell *cell;

    foreach (cell, order_keys) {
        if (strcmp(strVal(linitial(lfirst_node(List, cell))), column) == 0) {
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
