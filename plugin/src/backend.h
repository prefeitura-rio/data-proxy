#ifndef PG_DATA_PROXY_BACKEND_INTERNAL_H
#define PG_DATA_PROXY_BACKEND_INTERNAL_H

#include "postgres.h"
#include "access/tupdesc.h"
#include "utils/jsonb.h"
#include "utils/tuplestore.h"

/** One authorized scan request and its PostgreSQL result contract. The caller owns the output tuplestore. */
typedef struct ProxyBackendCall {
    const char *name;
    Jsonb *request;
    TupleDesc descriptor;
    Tuplestorestate *rows;
} ProxyBackendCall;

Oid pg_data_proxy_extension_owner(void);
void pg_data_proxy_backend_scan(const ProxyBackendCall *call);

#endif
