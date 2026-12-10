#include "postgres.h"
#include "explain.h"
#include "plan.h"
#include "commands/explain_format.h"
#include "lib/stringinfo.h"
#include "nodes/pg_list.h"

/** The fixed public text of each reason, in the order of ProxyReason. */
static const char *const reason_text[PROXY_REASON_COUNT] = {
    [PROXY_REASON_JOIN] = "join",
    [PROXY_REASON_HAVING] = "HAVING",
    [PROXY_REASON_QUERY_SHAPE] = "query shape",
    [PROXY_REASON_AGGREGATE_MODIFIER] = "aggregate modifier",
    [PROXY_REASON_FUNCTION] = "function or operator",
    [PROXY_REASON_TYPE] = "type",
    [PROXY_REASON_COLLATION] = "collation",
    [PROXY_REASON_EXPRESSION] = "expression",
    [PROXY_REASON_UNSAFE_QUALIFICATION] = "unsafe qualification",
    [PROXY_REASON_LOCAL_QUALIFICATION] = "local qualification",
    [PROXY_REASON_ORDERING_KEY] = "ordering key",
    [PROXY_REASON_ORDERING_OFF] = "ordering option off",
    [PROXY_REASON_AGGREGATION_OFF] = "aggregation option off",
    [PROXY_REASON_PUSHDOWN_GUC_OFF] = "pg_data_proxy.pushdown off",
    [PROXY_REASON_PUSHDOWN_TABLE_OFF] = "table option pushdown off",
    [PROXY_REASON_NO_UNIQUE_KEY] = "no unique key",
};

/** Join the recorded reasons in enum order, or return "none". */
static const char *reason_summary(const List *reasons)
{
    StringInfoData summary;

    if (reasons == NIL) {
        return "none";
    }

    initStringInfo(&summary);
    for (int reason = 0; reason < PROXY_REASON_COUNT; reason++) {
        if (list_member_int(reasons, reason)) {
            appendStringInfo(&summary, "%s%s", summary.len > 0 ? ", " : "", reason_text[reason]);
        }
    }

    return summary.data;
}

/** Explain execution placement without exposing caller data or running SPI. */
void pg_data_proxy_explain_scan(ForeignScanState *node, struct ExplainState *explain)
{
    const List *private = ((ForeignScan *)node->ss.ps.plan)->fdw_private;
    int candidates = list_length(list_nth(private, PROXY_PLAN_PREDICATES));
    bool aggregated = list_nth(private, PROXY_PLAN_AGGREGATE) != NIL;
    const char *predicates;

    ExplainPropertyText("pg_data_proxy aggregation", aggregated ? "DuckDB; complete groups" : "PostgreSQL-local",
                        explain);

    ExplainPropertyInteger("pg_data_proxy ordering keys", NULL, list_length(list_nth(private, PROXY_PLAN_ORDERING)),
                           explain);

    ExplainPropertyInteger("pg_data_proxy predicate candidates", NULL, candidates, explain);
    ExplainPropertyText("pg_data_proxy execution", "private SPI executor", explain);
    if (aggregated) {
        predicates = "complete remote aggregate input";
    } else if (candidates == 0) {
        predicates = "PostgreSQL-local";
    } else {
        predicates = "candidate pushdown; PostgreSQL recheck";
    }

    ExplainPropertyText("pg_data_proxy predicates", predicates, explain);
    ExplainPropertyText("pg_data_proxy local reasons", reason_summary(list_nth(private, PROXY_PLAN_REASONS)), explain);

    if (list_nth(private, PROXY_PLAN_LIMIT) != NIL) {
        ExplainPropertyText("pg_data_proxy fetch limit", strVal(linitial(list_nth(private, PROXY_PLAN_LIMIT))),
                            explain);
    }
}
