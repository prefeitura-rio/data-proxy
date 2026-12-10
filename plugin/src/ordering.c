#include "postgres.h"
#include "ordering.h"
#include "predicates.h"
#include "access/stratnum.h"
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
        !bms_is_empty(column->varnullingrels) || OidIsValid(column->varcollid) ||
        !pg_data_proxy_column_type(column->vartype)) {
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

        if (OidIsValid(equivalence->ec_collation)) {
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
