#ifndef PG_DATA_PROXY_EXPLAIN_H
#define PG_DATA_PROXY_EXPLAIN_H

#include "commands/explain_state.h"
#include "nodes/execnodes.h"

void pg_data_proxy_explain_scan(ForeignScanState *node, struct ExplainState *explain);

#endif
