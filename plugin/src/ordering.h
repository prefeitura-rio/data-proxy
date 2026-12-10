#ifndef PG_DATA_PROXY_ORDERING_H
#define PG_DATA_PROXY_ORDERING_H

#include "access/tupdesc.h"
#include "nodes/pathnodes.h"

List *pg_data_proxy_order_keys(const PlannerInfo *root, RelOptInfo *relation, Oid oid, TupleDesc output);
List *pg_data_proxy_fetch_limit(const PlannerInfo *root, RelOptInfo *relation, Oid oid, const List *order_keys,
                                bool all_pushed);

#endif
