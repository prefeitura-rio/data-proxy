#ifndef PG_DATA_PROXY_PREDICATES_H
#define PG_DATA_PROXY_PREDICATES_H

#include "plan.h"
#include "nodes/execnodes.h"
#include "nodes/pathnodes.h"
#include "utils/jsonb.h"
#include "wire.h"

ProxyType pg_data_proxy_wire_type(Oid type);
Integer *pg_data_proxy_type_node(Oid type);
bool pg_data_proxy_column_type(const Var *column);
bool pg_data_proxy_collation_exact(Oid collation, bool ordered);
bool pg_data_proxy_reject(RelOptInfo *relation, ProxyReason reason);
bool pg_data_proxy_reject_node(RelOptInfo *relation, const Node *node);
List *pg_data_proxy_plan_predicates(RelOptInfo *relation, Oid oid, List *clauses, List **values);
Jsonb *pg_data_proxy_scan_request(ForeignScanState *node, const List *values);

#endif
