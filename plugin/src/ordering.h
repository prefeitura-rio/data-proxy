#ifndef PG_DATA_PROXY_ORDERING_H
#define PG_DATA_PROXY_ORDERING_H

#include "access/tupdesc.h"
#include "nodes/pathnodes.h"

List *pg_data_proxy_order_keys(const PlannerInfo *root, const RelOptInfo *relation, Oid oid, TupleDesc output);

#endif
