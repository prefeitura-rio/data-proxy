#ifndef PG_DATA_PROXY_PLAN_H
#define PG_DATA_PROXY_PLAN_H

/*
 * Layout of the planner metadata in ForeignScan.fdw_private.
 *
 * Every list is a tree of String and Integer nodes. PostgreSQL copies, caches and
 * serializes both node types with the plan. An Integer holds a ProxyType,
 * ProxyOperator or ProxyAggregateKind value from wire.h, or a flag. A String
 * holds a column name. The metadata stores no pointer and no value of the caller.
 * The executor binds the values from fdw_exprs at each execution.
 *
 *   scan:       (predicates, ordering)
 *   aggregate:  (predicates, NIL, (table, groups, aggregates, tlist, filters))
 *
 *   predicate   (String column, Integer ProxyOperator, Integer ProxyType)
 *   order key   (String column, Integer ProxyType, Integer descending, Integer nulls_first)
 *   group       (String column, Integer ProxyType)
 *   aggregate   (Integer ProxyAggregateKind, String column or "" for a whole row, Integer ProxyType)
 */

#endif
