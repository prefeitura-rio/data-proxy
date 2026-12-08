#include "postgres.h"
#include "aggregates.h"
#include "options.h"
#include "predicates.h"
#include "wire.h"
#include "catalog/pg_aggregate.h"
#include "catalog/pg_type_d.h"
#include "nodes/makefuncs.h"
#include "optimizer/optimizer.h"
#include "optimizer/pathnode.h"
#include "optimizer/tlist.h"
#include "utils/fmgroids.h"
#include "utils/lsyscache.h"

/** Accept only bare supported columns from the one aggregate input relation. */
static bool aggregate_column(Node *node, RelOptInfo *input) {
  Var *column;

  if (!IsA(node, Var))
    return false;

  column = (Var *)node;
  return column->varno == input->relid && column->varlevelsup == 0 &&
         column->varattno > 0 && bms_is_empty(column->varnullingrels) &&
         !OidIsValid(column->varcollid) &&
         (column->vartype == INT8OID || column->vartype == BOOLOID);
}

/** Recognize only a non-null-extended whole row of this base relation. */
static bool aggregate_whole_row(Node *node, RelOptInfo *input, Oid table) {
  Var *row;

  if (!IsA(node, Var))
    return false;

  row = (Var *)node;
  return row->varno == input->relid && row->varlevelsup == 0 &&
         row->varattno == 0 && bms_is_empty(row->varnullingrels) &&
         !OidIsValid(row->varcollid) && row->vartype == get_rel_type_id(table);
}

/** Match aggregate identities and normalize safe whole-row counts to star. */
static const char *aggregate_name(Aggref *aggregate, RelOptInfo *input,
                                  Oid table, bool *star) {
  ProxyAggregateKind function;
  ProxyType type = PROXY_UNSUPPORTED;

  *star = aggregate->aggstar;

  if (aggregate->agglevelsup != 0 || aggregate->aggkind != AGGKIND_NORMAL ||
      aggregate->aggsplit != AGGSPLIT_SIMPLE || aggregate->aggdistinct != NIL ||
      aggregate->aggorder != NIL || aggregate->aggfilter != NULL ||
      aggregate->aggdirectargs != NIL || aggregate->aggvariadic ||
      OidIsValid(aggregate->inputcollid) || OidIsValid(aggregate->aggcollid))
    return NULL;

  switch (aggregate->aggfnoid) {
  case F_COUNT_:
  case F_COUNT_ANY:
    function = PROXY_COUNT;
    break;
  case F_SUM_INT8:
    function = PROXY_SUM;
    break;
  case F_AVG_INT8:
    function = PROXY_AVG;
    break;
  case F_MIN_INT8:
    function = PROXY_MIN;
    break;
  case F_MAX_INT8:
    function = PROXY_MAX;
    break;
  default:
    return NULL;
  }

  if (*star) {
    if (aggregate->aggfnoid != F_COUNT_ || aggregate->args != NIL)
      return NULL;
  } else {
    TargetEntry *argument;

    if (list_length(aggregate->args) != 1)
      return NULL;

    argument = linitial_node(TargetEntry, aggregate->args);
    if (argument->resjunk)
      return NULL;

    if (aggregate->aggfnoid == F_COUNT_ANY &&
        aggregate_whole_row((Node *)argument->expr, input, table)) {
      *star = true;
    } else {
      Var *column;

      if (!aggregate_column((Node *)argument->expr, input))
        return NULL;

      column = (Var *)argument->expr;
      type = column->vartype == INT8OID ? PROXY_INT8 : PROXY_BOOL;
    }
  }

  if (!pg_data_proxy_aggregate_supported(function, type, *star))
    return NULL;

  switch (function) {
  case PROXY_COUNT:
    return "count";
  case PROXY_SUM:
    return "sum";
  case PROXY_AVG:
    return "avg";
  case PROXY_MIN:
    return "min";
  case PROXY_MAX:
    return "max";
  default:
    return NULL;
  }
}

/** Build an upper path only when every input qualification can execute
 * remotely. */
void pg_data_proxy_add_aggregate_path(PlannerInfo *root, RelOptInfo *input,
                                      Oid table, RelOptInfo *output) {
  List *values;
  List *predicates;
  List *groups = NIL;
  List *aggregates = NIL;
  List *tlist = NIL;
  List *metadata;
  ListCell *cell;
  int position = 0;

  if (input->reloptkind != RELOPT_BASEREL || !root->parse->hasAggs ||
      root->parse->groupingSets != NIL || root->parse->havingQual != NULL ||
      root->parse->hasTargetSRFs || root->parse->hasWindowFuncs)
    return;

  predicates = pg_data_proxy_plan_predicates(input, table,
                                             input->baserestrictinfo, &values);
  if (list_length(predicates) != list_length(input->baserestrictinfo))
    return;

  foreach (cell, output->reltarget->exprs) {
    Expr *expression = lfirst(cell);
    Index reference =
        get_pathtarget_sortgroupref(output->reltarget, position++);

    if (reference &&
        get_sortgroupref_clause_noerr(reference, root->parse->groupClause)) {
      Var *column;
      TargetEntry *entry;
      SortGroupClause *clause =
          get_sortgroupref_clause(reference, root->parse->groupClause);

      if (!aggregate_column((Node *)expression, input))
        return;

      column = (Var *)expression;
      if (get_opcode(clause->eqop) !=
          (column->vartype == INT8OID ? F_INT8EQ : F_BOOLEQ))
        return;

      groups = lappend(
          groups,
          list_make2(
              makeString(get_attname(table, column->varattno, false)),
              makeString(column->vartype == INT8OID ? "bigint" : "boolean")));
      entry = makeTargetEntry(expression, (AttrNumber)(list_length(tlist) + 1),
                              NULL, false);
      entry->ressortgroupref = reference;
      tlist = lappend(tlist, entry);
    }
  }

  foreach (cell, output->reltarget->exprs) {
    Expr *expression = lfirst(cell);

    if (IsA(expression, Var)) {
      if (tlist_member(expression, tlist) == NULL)
        return;
    } else if (IsA(expression, Aggref)) {
      Aggref *aggregate = (Aggref *)expression;
      bool star;
      const char *name = aggregate_name(aggregate, input, table, &star);
      Var *column = NULL;

      if (name == NULL)
        return;

      if (tlist_member(expression, tlist) != NULL)
        continue;

      if (!star)
        column = (Var *)linitial_node(TargetEntry, aggregate->args)->expr;

      aggregates = lappend(
          aggregates,
          list_make3(
              makeString(pstrdup(name)),
              makeString(column == NULL
                             ? ""
                             : get_attname(table, column->varattno, false)),
              makeString(column == NULL               ? "star"
                         : column->vartype == INT8OID ? "bigint"
                                                      : "boolean")));
      tlist = add_to_flat_tlist(tlist, list_make1(expression));
    } else {
      return;
    }
  }

  if (aggregates == NIL ||
      list_length(groups) != list_length(root->parse->groupClause))
    return;

  metadata =
      list_make5(makeConst(OIDOID, -1, InvalidOid, sizeof(Oid),
                           ObjectIdGetDatum(table), false, true),
                 groups, aggregates, tlist, list_make2(predicates, values));
  output->fdw_private = metadata;
  /* Boolean key cardinality is public and never exceeds three values per key.
   */
  output->rows = 1;
  foreach (cell, groups) {
    List *group = lfirst(cell);

    if (strcmp(strVal(lsecond(group)), "boolean") != 0) {
      output->rows = PG_DATA_PROXY_DEFAULT_ROWS;
      break;
    }
    output->rows = Min(output->rows * 3, PG_DATA_PROXY_DEFAULT_ROWS);
  }
  add_path(output, (Path *)create_foreign_upper_path(
                       root, output, output->reltarget, output->rows, 0, 10,
                       10 + output->rows * 0.005, NIL, NULL, NIL, metadata));
}
