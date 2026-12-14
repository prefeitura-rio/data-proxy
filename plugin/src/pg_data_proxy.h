#ifndef PG_DATA_PROXY_H
#define PG_DATA_PROXY_H

#include "utils/jsonb.h"
#include "utils/tuplestore.h"
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include "postgres.h"
#include "nodes/pathnodes.h"
#include "nodes/execnodes.h"
#include "access/tupdesc.h"
#include "commands/explain_state.h"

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
 *   reasons     a Bitmapset of ProxyReason values. EXPLAIN prints them in enum order.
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

typedef enum ProxyType {
    PROXY_UNSUPPORTED,
    PROXY_INT2,
    PROXY_INT4,
    PROXY_INT8,
    PROXY_BOOL,
    PROXY_UUID,
    PROXY_DATE,
    PROXY_TIMESTAMP,
    PROXY_TIMESTAMPTZ,
    PROXY_TEXT,
    PROXY_NUMERIC
} ProxyType;

/** A text value, a numeric value, a uuid and a date or timestamp travel as text of at most this many bytes, with the
 * NUL. A predicate tree has at most PROXY_TREE_DEPTH levels. PROXY_PROTOCOL_VERSION is the version of the request that
 * the plugin sends to a reader. A change to the shape of a request raises it, and the readers in
 * sync/src/sync/templates/postgres/views/routing/scan.sql reject any other value. */
enum { PROXY_TEXT_CAPACITY = 256, PROXY_TREE_DEPTH = 32, PROXY_PROTOCOL_VERSION = 4 };

typedef enum ProxyOperator {
    PROXY_EQ,
    PROXY_NEQ,
    PROXY_LT,
    PROXY_LTE,
    PROXY_GT,
    PROXY_GTE,
    PROXY_IS_NULL,
    PROXY_IS_NOT_NULL,
    PROXY_EQ_ANY,
    PROXY_NEQ_ALL,
    PROXY_DISTINCT,
    PROXY_INVALID_OPERATOR
} ProxyOperator;

/** A predicate tree node is a combinator over child nodes. */
typedef enum ProxyCombine { PROXY_LEAF, PROXY_AND, PROXY_OR, PROXY_NOT } ProxyCombine;

typedef enum ProxyAggregateKind {
    PROXY_COUNT,
    PROXY_SUM,
    PROXY_AVG,
    PROXY_MIN,
    PROXY_MAX,
    PROXY_INVALID_AGGREGATE
} ProxyAggregateKind;

/** The name of a column and its wire type, for a comparison, an ordering key or a grouping key. */
typedef struct ProxyColumn {
    const char *name;
    ProxyType type;
} ProxyColumn;

/** One authorized scan request and its PostgreSQL result contract. The caller owns the output tuplestore. */
typedef struct ProxyBackendCall {
    const char *name;
    Jsonb *request;
    TupleDesc descriptor;
    Tuplestorestate *rows;
} ProxyBackendCall;

Oid pg_data_proxy_extension_owner(void);
void pg_data_proxy_backend_scan(const ProxyBackendCall *call);

bool pg_data_proxy_aggregate_supported(ProxyAggregateKind function, ProxyType type, bool star);
bool pg_data_proxy_comparison_supported(ProxyType column, ProxyOperator operation, ProxyType value);

/** The builder of a request. The caller opens a request, pushes the members in this order, and closes it: the
 * predicates, then the ordering or the grouping and the aggregates, then the limit. A builder never sees a backend
 * value. The caller gives a JsonbValue, which holds the output text that PostgreSQL built. An invalid call raises an
 * error, because the planner builds every request from catalog data. */
void pg_data_proxy_open(JsonbParseState **state, const char *operation);
Jsonb *pg_data_proxy_close(JsonbParseState **state);
void pg_data_proxy_begin_list(JsonbParseState **state, const char *name);
void pg_data_proxy_end_list(JsonbParseState **state);
void pg_data_proxy_begin_tree(JsonbParseState **state, ProxyCombine combine);
void pg_data_proxy_end_tree(JsonbParseState **state);
void pg_data_proxy_begin_comparison(JsonbParseState **state, ProxyColumn column, ProxyOperator operation);
void pg_data_proxy_end_comparison(JsonbParseState **state);
void pg_data_proxy_push_value(JsonbParseState **state, const JsonbValue *value);
void pg_data_proxy_begin_array_value(JsonbParseState **state);
void pg_data_proxy_null_array_value(JsonbParseState **state);
void pg_data_proxy_push_element(JsonbParseState **state, const JsonbValue *value);
void pg_data_proxy_end_array_value(JsonbParseState **state);
void pg_data_proxy_push_order(JsonbParseState **state, ProxyColumn column, bool descending, bool nulls_first);
void pg_data_proxy_push_group(JsonbParseState **state, ProxyColumn column);
void pg_data_proxy_push_aggregate(JsonbParseState **state, ProxyAggregateKind function, ProxyColumn column);
void pg_data_proxy_push_limit(JsonbParseState **state, int64_t fetch);

#define PG_DATA_PROXY_DEFAULT_ROWS 1000.0
#define PG_DATA_PROXY_STARTUP_COST 10.0
#define PG_DATA_PROXY_AGGREGATE_ROW_COST 0.005
#define PG_DATA_PROXY_SORT_COST_FACTOR 1.2
#define PG_DATA_PROXY_BOOLEAN_GROUP_VALUES 3
#define PG_DATA_PROXY_FETCH_ROWS 1024
#define PG_DATA_PROXY_ROW_CONTEXT_BYTES 8192

/* Read one option of a foreign table, or NULL when it is absent. */
const char *pg_data_proxy_table_option(Oid relation, const char *name);
bool pg_data_proxy_switch(Oid relation, const char *name, bool fallback);
/* Return the declared unique key column, or NULL. Raise 22023 when the foreign table has no such column. */
const char *pg_data_proxy_unique_key(Oid relation);
/* Resolve the trusted reader of the read_function option, or raise an error. */
Oid pg_data_proxy_executor_function(const char *name);
/* Resolve the trusted reader of the aggregate_function option, or raise an error. */
Oid pg_data_proxy_aggregate_function(const char *name);

/* Report whether the pg_data_proxy.pushdown setting or the pushdown table option turns pushdown off. */
bool pg_data_proxy_pushdown_off(RelOptInfo *relation, Oid oid);
/* Define the pg_data_proxy.pushdown setting. */
void pg_data_proxy_define_settings(void);

/* Parse a public row estimate without modifying output on failure. */
bool pg_data_proxy_parse_rows(const char *input, double *output);

ProxyType pg_data_proxy_wire_type(Oid type);
Integer *pg_data_proxy_type_node(Oid type);
bool pg_data_proxy_column_type(const Var *column);

/** Print a date or timestamp with its output function under DateStyle ISO and TimeZone UTC, so the text depends on
 * neither the session nor the database. */
const char *pg_data_proxy_temporal_output(Oid output, Datum datum);

/** Render trusted range and policy data as parenthesized DuckDB conditions. NULL policy permits no query. */
const char *pg_data_proxy_render_range(Jsonb *range, const char *name, const char *type);
const char *pg_data_proxy_render_policy(Jsonb *policy);

/** Resolve execution-time access as the extension owner and compose a plain DuckLake scan. */
const char *pg_data_proxy_compose(Oid table);
bool pg_data_proxy_collation_exact(Oid collation, bool ordered);
bool pg_data_proxy_const_fits(const Const *constant);
bool pg_data_proxy_reject(RelOptInfo *relation, ProxyReason reason);
bool pg_data_proxy_reject_node(RelOptInfo *relation, const Node *node);
List *pg_data_proxy_plan_predicates(RelOptInfo *relation, Oid oid, List *clauses, List **values);
Jsonb *pg_data_proxy_scan_request(ForeignScanState *node, const List *values);

List *pg_data_proxy_order_keys(const PlannerInfo *root, RelOptInfo *relation, Oid oid, TupleDesc output);
List *pg_data_proxy_fetch_limit(const PlannerInfo *root, RelOptInfo *relation, Oid oid, const List *order_keys,
                                bool all_pushed);

enum ProxyAggregateMetadata { PROXY_AGG_TABLE, PROXY_AGG_GROUPS, PROXY_AGG_ITEMS, PROXY_AGG_TLIST, PROXY_AGG_FILTERS };

void pg_data_proxy_add_aggregate_path(PlannerInfo *root, RelOptInfo *input, Oid table, RelOptInfo *output);

void pg_data_proxy_explain_scan(ForeignScanState *node, struct ExplainState *explain);

void pg_data_proxy_begin_scan(ForeignScanState *node, int flags);
TupleTableSlot *pg_data_proxy_iterate_scan(ForeignScanState *node);
void pg_data_proxy_rescan(ForeignScanState *node);
void pg_data_proxy_end_scan(ForeignScanState *node);

#endif
