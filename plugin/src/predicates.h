#ifndef PG_DATA_PROXY_PREDICATES_H
#define PG_DATA_PROXY_PREDICATES_H

#include "nodes/execnodes.h"
#include "nodes/pathnodes.h"
#include "utils/jsonb.h"

Integer *pg_data_proxy_type_node(Oid type);
List *pg_data_proxy_plan_predicates(RelOptInfo *relation, Oid oid, List *clauses, List **values);
Jsonb *pg_data_proxy_scan_request(ForeignScanState *node, const List *values);

#endif
