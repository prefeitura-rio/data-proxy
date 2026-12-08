#ifndef PG_DATA_PROXY_PREDICATES_H
#define PG_DATA_PROXY_PREDICATES_H

#include "nodes/execnodes.h"
#include "nodes/pathnodes.h"
#include "utils/jsonb.h"

List *pg_data_proxy_plan_predicates(RelOptInfo *relation, Oid oid,
                                    List *clauses, List **values);
Jsonb *pg_data_proxy_scan_request(ForeignScanState *node, List *values);

#endif
