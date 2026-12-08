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
static ProxyType wire_type(Oid type) {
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
static const char *comparison(Oid function) {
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
static const char *scan_comparison(Oid oid, Var *column, Oid value_type) {
  const char *operator;
  char *name;

  operator = comparison(get_opcode(oid));
  if (!pg_data_proxy_comparison_supported(wire_type(column->vartype),
                                          pg_data_proxy_operator(operator),
                                          wire_type(value_type)))
    return NULL;

  name = get_opname(oid);
  if (name == NULL ||
      oid != OpernameGetOprid(
                 list_make2(makeString("pg_catalog"), makeString(name)),
                 column->vartype, value_type))
    return NULL;

  return operator;
}

/** Accept only supported columns of this scan, without casts or outer Vars. */
static bool scan_column(Node *node, Index relation) {
  Var *column;

  if (!IsA(node, Var))
    return false;

  column = (Var *)node;

  return column->varno == relation && column->varlevelsup == 0 &&
         column->varattno > 0 && !OidIsValid(column->varcollid) &&
         (column->vartype == INT8OID || column->vartype == BOOLOID);
}

/** Classify independent conjunction terms while retaining all local quals. */
List *pg_data_proxy_plan_predicates(RelOptInfo *relation, Oid oid,
                                    List *clauses, List **values) {
  List *predicates = NIL;
  ListCell *cell;

  *values = NIL;

  foreach (cell, clauses) {
    RestrictInfo *restriction = lfirst_node(RestrictInfo, cell);
    Node *clause = (Node *)restriction->clause;
    Var *column;
    Expr *value;
    const char *operator;

    if (restriction->pseudoconstant ||
        !restriction_is_securely_promotable(restriction, relation))
      continue;

    if (IsA(clause, OpExpr)) {
      OpExpr *operation = (OpExpr *)clause;
      Node *left;
      Node *right;
      Oid value_type;

      if (operation->opretset || operation->opresulttype != BOOLOID ||
          OidIsValid(operation->inputcollid) ||
          OidIsValid(operation->opcollid) || list_length(operation->args) != 2)
        continue;

      left = linitial(operation->args);
      right = lsecond(operation->args);

      if (!scan_column(left, relation->relid) ||
          !(IsA(right, Const) ||
            (IsA(right, Param) && ((Param *)right)->paramkind == PARAM_EXTERN)))
        continue;

      column = (Var *)left;
      value_type = exprType(right);

      operator = scan_comparison(operation->opno, column, value_type);
      if (operator == NULL)
        continue;

      value = (Expr *)right;
    } else if (IsA(clause, ScalarArrayOpExpr)) {
      ScalarArrayOpExpr *operation = (ScalarArrayOpExpr *)clause;
      Node *left;
      Node *right;

      if (OidIsValid(operation->inputcollid) ||
          list_length(operation->args) != 2)
        continue;

      left = linitial(operation->args);
      right = lsecond(operation->args);

      if (!scan_column(left, relation->relid) ||
          !(IsA(right, Const) ||
            (IsA(right, Param) && ((Param *)right)->paramkind == PARAM_EXTERN)))
        continue;

      column = (Var *)left;
      operator = scan_comparison(operation->opno, column,
                                 get_element_type(exprType(right)));
      if (operator == NULL)
        continue;

      if (operation->useOr && strcmp(operator, "eq") == 0)
        operator = "eq_any";
      else if (!operation->useOr && strcmp(operator, "neq") == 0)
        operator = "neq_all";
      else
        continue;

      value = (Expr *)right;
    } else if (IsA(clause, NullTest)) {
      NullTest *test = (NullTest *)clause;

      if (test->argisrow || !scan_column((Node *)test->arg, relation->relid))
        continue;

      column = (Var *)test->arg;
      operator = test->nulltesttype == IS_NULL ? "is_null" : "is_not_null";
      value = (Expr *)makeNullConst(column->vartype, -1, InvalidOid);
    } else {
      continue;
    }

    predicates = lappend(
        predicates,
        list_make3(
            makeString(get_attname(oid, column->varattno, false)),
            makeString(pstrdup(operator)),
            makeString(column->vartype == INT8OID ? "bigint" : "boolean")));
    *values = lappend(*values, value);
  }

  return predicates;
}

/** Copy one backend scalar or array element into a backend-free wire value. */
static ProxyAtom wire_value(ExprState *expression, Datum datum, bool isnull) {
  Oid type = exprType((Node *)expression->expr);
  Oid element = get_element_type(type);
  ProxyAtom value = {.is_null = isnull};

  if (isnull)
    return value;

  if (OidIsValid(element))
    type = element;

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
  default:
    elog(ERROR, "unsupported pg_data_proxy value type");
  }

  return value;
}

/** Bind current values and encode them through the backend-free request
 * builder. */
Jsonb *pg_data_proxy_scan_request(ForeignScanState *node, List *values) {
  List *private = ((ForeignScan *)node->ss.ps.plan)->fdw_private;
  List *predicates = linitial(private);
  List *ordering = lsecond(private);
  List *aggregate = list_length(private) > 2 ? lthird(private) : NIL;
  List *group_metadata =
      aggregate == NIL ? NIL : list_nth(aggregate, PROXY_AGG_GROUPS);
  List *item_metadata =
      aggregate == NIL ? NIL : list_nth(aggregate, PROXY_AGG_ITEMS);
  int group_count = list_length(group_metadata);
  int item_count = list_length(item_metadata);
  ProxyGroup *groups =
      group_count == 0 ? NULL : palloc0_array(ProxyGroup, group_count);
  ProxyAggregate *items =
      item_count == 0 ? NULL : palloc0_array(ProxyAggregate, item_count);
  int count = list_length(predicates);
  int keys = list_length(ordering);
  ProxyPredicate *wire =
      count == 0 ? NULL : palloc0_array(ProxyPredicate, count);
  ProxyOrder *order = keys == 0 ? NULL : palloc0_array(ProxyOrder, keys);
  ListCell *cell;
  size_t capacity;
  char *json;
  Jsonb *request;

  Assert(count == list_length(values));

  foreach (cell, predicates) {
    int index = foreach_current_index(cell);
    List *metadata = lfirst(cell);
    ExprState *expression = list_nth(values, index);
    ProxyPredicate *predicate = &wire[index];
    bool isnull;
    Datum datum;

    predicate->column = strVal(linitial(metadata));
    predicate->operation = pg_data_proxy_operator(strVal(lsecond(metadata)));
    predicate->type = strcmp(strVal(lthird(metadata)), "bigint") == 0
                          ? PROXY_INT8
                          : PROXY_BOOL;

    if (predicate->operation == PROXY_IS_NULL ||
        predicate->operation == PROXY_IS_NOT_NULL)
      continue;

    datum = ExecEvalExprSwitchContext(expression, node->ss.ps.ps_ExprContext,
                                      &isnull);

    if (predicate->operation == PROXY_EQ_ANY ||
        predicate->operation == PROXY_NEQ_ALL) {
      predicate->array_is_null = isnull;

      if (!isnull) {
        ArrayType *array = DatumGetArrayTypePCopy(datum);
        ArrayIterator iterator = array_create_iterator(array, 0, NULL);
        int length = ArrayGetNItems(ARR_NDIM(array), ARR_DIMS(array));
        ProxyAtom *elements = palloc0_array(ProxyAtom, length);
        Datum element;
        bool element_null;
        int index = 0;

        while (array_iterate(iterator, &element, &element_null)) {
          CHECK_FOR_INTERRUPTS();
          elements[index++] = wire_value(expression, element, element_null);
        }

        Assert(index == length);
        predicate->elements = elements;
        predicate->count = length;
        array_free_iterator(iterator);
        pfree(array);
      }
    } else {
      predicate->value = wire_value(expression, datum, isnull);
    }
  }

  foreach (cell, ordering) {
    List *metadata = lfirst(cell);
    ProxyOrder *key = &order[foreach_current_index(cell)];

    key->column = strVal(linitial(metadata));
    key->type = strcmp(strVal(lsecond(metadata)), "bigint") == 0 ? PROXY_INT8
                                                                 : PROXY_BOOL;
    key->descending = strcmp(strVal(lthird(metadata)), "desc") == 0;
    key->nulls_first = strcmp(strVal(lfourth(metadata)), "first") == 0;
  }

  foreach (cell, group_metadata) {
    List *metadata = lfirst(cell);
    ProxyGroup *group = &groups[foreach_current_index(cell)];
    group->column = strVal(linitial(metadata));
    group->type = strcmp(strVal(lsecond(metadata)), "bigint") == 0 ? PROXY_INT8
                                                                   : PROXY_BOOL;
  }

  foreach (cell, item_metadata) {
    List *metadata = lfirst(cell);
    ProxyAggregate *item = &items[foreach_current_index(cell)];
    const char *column = strVal(lsecond(metadata));
    const char *type = strVal(lthird(metadata));
    item->function = pg_data_proxy_aggregate(strVal(linitial(metadata)));
    item->column = *column == '\0' ? NULL : column;
    item->type = strcmp(type, "star") == 0     ? PROXY_UNSUPPORTED
                 : strcmp(type, "bigint") == 0 ? PROXY_INT8
                                               : PROXY_BOOL;
  }

  CHECK_FOR_INTERRUPTS();
  capacity =
      aggregate == NIL
          ? pg_data_proxy_request_json(wire, count, order, keys, NULL, 0)
          : pg_data_proxy_aggregate_json(wire, count, groups, group_count,
                                         items, item_count, NULL, 0);
  if (capacity == 0)
    elog(ERROR, "invalid pg_data_proxy request state");

  CHECK_FOR_INTERRUPTS();
  json = palloc(capacity);
  if ((aggregate == NIL ? pg_data_proxy_request_json(wire, count, order, keys,
                                                     json, capacity)
                        : pg_data_proxy_aggregate_json(
                              wire, count, groups, group_count, items,
                              item_count, json, capacity)) != capacity)
    elog(ERROR, "pg_data_proxy request encoding failed");

  CHECK_FOR_INTERRUPTS();
  request =
      DatumGetJsonbP(DirectFunctionCall1(jsonb_in, CStringGetDatum(json)));
  pfree(json);

  for (int index = 0; index < count; index++) {
    if (wire[index].elements != NULL)
      pfree((void *)wire[index].elements);
  }

  if (groups != NULL)
    pfree(groups);
  if (items != NULL)
    pfree(items);
  if (wire != NULL)
    pfree(wire);
  if (order != NULL)
    pfree(order);

  return request;
}
