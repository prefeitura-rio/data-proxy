#ifndef PG_DATA_PROXY_AGGREGATES_H
#define PG_DATA_PROXY_AGGREGATES_H

#include "nodes/pathnodes.h"

enum ProxyAggregateMetadata {
  PROXY_AGG_TABLE,
  PROXY_AGG_GROUPS,
  PROXY_AGG_ITEMS,
  PROXY_AGG_TLIST,
  PROXY_AGG_FILTERS
};

void pg_data_proxy_add_aggregate_path(PlannerInfo *root, RelOptInfo *input,
                                      Oid table, RelOptInfo *output);

#endif
