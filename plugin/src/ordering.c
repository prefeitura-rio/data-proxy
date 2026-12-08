#include "postgres.h"
#include "ordering.h"
#include "catalog/pg_opfamily_d.h"
#include "catalog/pg_type_d.h"
#include "nodes/makefuncs.h"
#include "utils/lsyscache.h"

/** Require a bare scan column with an identical callback output representation.
 */
static bool order_column(Var *column, RelOptInfo *relation, Oid oid,
                         TupleDesc output) {
  int position = 0;
  int index;

  if (column->varno != relation->relid || column->varlevelsup != 0 ||
      column->varattno <= 0 || !bms_is_empty(column->varnullingrels) ||
      OidIsValid(column->varcollid) ||
      (column->vartype != INT8OID && column->vartype != BOOLOID))
    return false;

  for (index = 1; index < column->varattno; index++) {
    if (OidIsValid(get_atttype(oid, index)))
      position++;
  }

  for (index = 0; index < output->natts; index++) {
    Form_pg_attribute attribute = TupleDescAttr(output, index);

    if (attribute->attisdropped)
      continue;

    if (position-- == 0)
      return attribute->atttypid == column->vartype &&
             strcmp(NameStr(attribute->attname),
                    get_attname(oid, column->varattno, false)) == 0;
  }

  return false;
}

/** Accept the complete requested ordering or leave sorting in PostgreSQL. */
List *pg_data_proxy_order_keys(PlannerInfo *root, RelOptInfo *relation, Oid oid,
                               TupleDesc output) {
  List *keys = NIL;
  ListCell *cell;

  if (relation->reloptkind != RELOPT_BASEREL)
    return NIL;

  foreach (cell, root->query_pathkeys) {
    PathKey *key = lfirst_node(PathKey, cell);
    EquivalenceClass *equivalence = key->pk_eclass;
    ListCell *member_cell;
    Var *column = NULL;

    if (equivalence->ec_has_volatile || OidIsValid(equivalence->ec_collation) ||
        (key->pk_cmptype != COMPARE_LT && key->pk_cmptype != COMPARE_GT))
      return NIL;

    foreach (member_cell, equivalence->ec_members) {
      EquivalenceMember *member = lfirst_node(EquivalenceMember, member_cell);
      Var *candidate;

      if (member->em_is_const || member->em_is_child ||
          !IsA(member->em_expr, Var))
        continue;

      candidate = (Var *)member->em_expr;
      if (member->em_datatype != candidate->vartype ||
          !order_column(candidate, relation, oid, output))
        continue;

      if ((candidate->vartype == INT8OID &&
           key->pk_opfamily == INTEGER_BTREE_FAM_OID) ||
          (candidate->vartype == BOOLOID &&
           key->pk_opfamily == BOOL_BTREE_FAM_OID)) {
        column = candidate;
        break;
      }
    }

    if (column == NULL)
      return NIL;

    keys = lappend(
        keys, list_make4(
                  makeString(get_attname(oid, column->varattno, false)),
                  makeString(column->vartype == INT8OID ? "bigint" : "boolean"),
                  makeString(key->pk_cmptype == COMPARE_LT ? "asc" : "desc"),
                  makeString(key->pk_nulls_first ? "first" : "last")));
  }

  return keys;
}
