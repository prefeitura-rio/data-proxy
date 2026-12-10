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
 *   plan        (predicates, ordering, reasons, aggregate, limit), in the order of ProxyPlan
 *   scan        aggregate is NIL
 *   aggregate   ordering is NIL, reasons is NIL and aggregate is (table, groups, aggregates, tlist, filters)
 *   reasons     an integer list of ProxyReason values, in no order. EXPLAIN prints them in enum order.
 *   limit       NIL, or a list of one String that holds the decimal count of rows to fetch (LIMIT plus OFFSET)
 *
 *   predicate   (String column, Integer ProxyOperator, Integer ProxyType)
 *   order key   (String column, Integer ProxyType, Integer descending, Integer nulls_first)
 *   group       (String column, Integer ProxyType)
 *   aggregate   (Integer ProxyAggregateKind, String column or "" for a whole row, Integer ProxyType)
 */

/** The slots of the plan metadata in ForeignScan.fdw_private. */
typedef enum ProxyPlan {
    PROXY_PLAN_PREDICATES,
    PROXY_PLAN_ORDERING,
    PROXY_PLAN_REASONS,
    PROXY_PLAN_AGGREGATE,
    PROXY_PLAN_LIMIT
} ProxyPlan;

/** Why work stays in PostgreSQL. Each value names a public category and never a column, value or claim. */
typedef enum ProxyReason {
    PROXY_REASON_JOIN,
    PROXY_REASON_HAVING,
    PROXY_REASON_QUERY_SHAPE,
    PROXY_REASON_AGGREGATE_MODIFIER,
    PROXY_REASON_FUNCTION,
    PROXY_REASON_TYPE,
    PROXY_REASON_COLLATION,
    PROXY_REASON_EXPRESSION,
    PROXY_REASON_UNSAFE_QUALIFICATION,
    PROXY_REASON_LOCAL_QUALIFICATION,
    PROXY_REASON_ORDERING_KEY,
    PROXY_REASON_ORDERING_OFF,
    PROXY_REASON_AGGREGATION_OFF,
    PROXY_REASON_PUSHDOWN_GUC_OFF,
    PROXY_REASON_PUSHDOWN_TABLE_OFF,
    PROXY_REASON_NO_UNIQUE_KEY,
    PROXY_REASON_COUNT
} ProxyReason;

#endif
