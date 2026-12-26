#ifndef PG_DATA_PROXY_BACKEND_API_H
#define PG_DATA_PROXY_BACKEND_API_H

#include "postgres.h"
#include "access/tupdesc.h"
#include "utils/jsonb.h"
#include "utils/tuplestore.h"

/** Library backends compile against the PostgreSQL major version of their host. */
enum { PG_DATA_PROXY_BACKEND_ABI_VERSION = 1 };

/** The core owns every object. Append rows that match descriptor directly to rows.
 * Do not free or retain these objects. Honor work_mem through the supplied tuplestore.
 * Resolve no claims or privileges: the core supplies authorized policy and runs scan as its owner. */
typedef struct PgDataProxyBackendScan {
    Jsonb *request;
    TupleDesc descriptor;
    Tuplestorestate *rows;
} PgDataProxyBackendScan;

/** A versioned library interface. scan enforces policy, slices and every requested exact operation.
 * Raise PostgreSQL errors on failure. Honor cancellation and external-call timeouts.
 * Keep the entry point free of source reads. The core may inspect the API without executing scan. */
typedef struct PgDataProxyBackendApi {
    uint32 abi_version;
    uint32 struct_size;
    void (*scan)(const PgDataProxyBackendScan *scan);
} PgDataProxyBackendApi;

typedef const PgDataProxyBackendApi *(*PgDataProxyBackendEntrypoint)(void);

/** Export this symbol from the library that owns the registered C handler. */
extern PGDLLEXPORT const PgDataProxyBackendApi *pg_data_proxy_backend(void);

/** Core services, independent of any source engine or RPC. Returned text lives in the caller memory context. */
enum { PG_DATA_PROXY_CORE_ABI_VERSION = 1 };
typedef struct PgDataProxyCoreApi {
    uint32 abi_version;
    uint32 struct_size;
    uint64 (*scan)(Oid table, TupleDesc descriptor, Tuplestorestate *rows, const Jsonb *work);
    const char *(*column_type)(Oid table, AttrNumber column);
    const char *(*bound_text)(Oid type, Datum value);
} PgDataProxyCoreApi;
typedef const PgDataProxyCoreApi *(*PgDataProxyCoreEntrypoint)(void);
extern PGDLLEXPORT const PgDataProxyCoreApi *pg_data_proxy_core(void);

#endif
