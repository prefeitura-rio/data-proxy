#ifndef PG_DATA_PROXY_BACKEND_API_H
#define PG_DATA_PROXY_BACKEND_API_H

#include "postgres.h"
#include "access/tupdesc.h"
#include "utils/jsonb.h"
#include "utils/tuplestore.h"

/** Library backends compile against the PostgreSQL major version of their host. */
enum { PROXY_BACKEND_ABI_VERSION = 1 };

/** The backend transfers a new descriptor and a readable tuplestore to the core.
 * The core checks the descriptor before reading any row and consumes both objects.
 * Allocate them in the current PostgreSQL memory context. Do not retain the request after scan returns. */
typedef struct ProxyBackendResult {
    TupleDesc descriptor;
    Tuplestorestate *rows;
} ProxyBackendResult;

/** A versioned library interface. scan enforces the request's policy, slices and exact operations.
 * Raise PostgreSQL errors on failure. Honor cancellation, and never return a partial answer after an error. */
typedef struct ProxyBackendApi {
    uint32 abi_version;
    uint32 struct_size;
    ProxyBackendResult (*scan)(Jsonb *request);
} ProxyBackendApi;

typedef const ProxyBackendApi *(*ProxyBackendEntrypoint)(void);

/** Export this symbol from the library that owns the registered C handler. */
extern PGDLLEXPORT const ProxyBackendApi *data_proxy_backend(void);

#endif
