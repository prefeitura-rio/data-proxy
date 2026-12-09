#ifndef PG_DATA_PROXY_SCAN_H
#define PG_DATA_PROXY_SCAN_H

#include "nodes/execnodes.h"

void pg_data_proxy_begin_scan(ForeignScanState *node, int flags);
TupleTableSlot *pg_data_proxy_iterate_scan(ForeignScanState *node);
void pg_data_proxy_rescan(ForeignScanState *node);
void pg_data_proxy_end_scan(ForeignScanState *node);

#endif
