#include "postgres.h"
#include "explain.h"
#include "commands/explain_format.h"
#include "nodes/pg_list.h"

/** Explain execution placement without exposing caller data or running SPI. */
void pg_data_proxy_explain_scan(ForeignScanState *node, struct ExplainState *explain)
{
    const List *private = ((ForeignScan *)node->ss.ps.plan)->fdw_private;
    int candidates = list_length(linitial(private));
    bool aggregated = list_length(private) > 2;
    const char *predicates;

    ExplainPropertyText("pg_data_proxy aggregation", aggregated ? "DuckDB; complete groups" : "PostgreSQL-local",
                        explain);

    ExplainPropertyInteger("pg_data_proxy ordering keys", NULL, list_length(lsecond(private)), explain);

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
}
