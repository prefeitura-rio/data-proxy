#ifndef PG_DATA_PROXY_BACKEND_API_H
#define PG_DATA_PROXY_BACKEND_API_H

#include "postgres.h"
#include "access/tupdesc.h"
#include "utils/jsonb.h"
#include "utils/array.h"
#include "utils/tuplestore.h"

/** Library backends compile against the PostgreSQL major version of their host. */
enum { PG_DATA_PROXY_BACKEND_ABI_VERSION = 1 };

/** The core owns the request, descriptor and callback memory context. Backends own state.
 * Keep persistent allocations in that context, not an SPI procedure context.
 * The core supplies authorized policy and invokes callbacks as the extension owner. */
typedef struct PgDataProxyBackendScan {
    Jsonb *request;
    TupleDesc descriptor;
    void *state;
} PgDataProxyBackendScan;

/** A versioned stream interface. Enforce policy, slices and every requested exact operation.
 * Raise PostgreSQL errors on failure. Honor cancellation and external-call timeouts.
 * Keep the entry point free of source reads. The core may inspect the API without executing scan. */
typedef struct PgDataProxyBackendApi {
    uint32 abi_version;
    uint32 struct_size;
    void (*open)(PgDataProxyBackendScan *scan);
    /** Append at most max_rows rows. Return true when another fetch may produce rows. */
    bool (*fetch)(const PgDataProxyBackendScan *scan, Tuplestorestate *rows, int max_rows);
    void (*close)(PgDataProxyBackendScan *scan);
} PgDataProxyBackendApi;

typedef const PgDataProxyBackendApi *(*PgDataProxyBackendEntrypoint)(void);

/** Export this symbol from the library that owns the registered C handler. */
extern PGDLLEXPORT const PgDataProxyBackendApi *pg_data_proxy_backend(void);

/** Core services, independent of any source engine or RPC. Returned text lives in the caller memory context. */
enum { PG_DATA_PROXY_CORE_ABI_VERSION = 1 };
typedef struct PgDataProxyCoreApi {
    uint32 abi_version;
    uint32 struct_size;
    /** Fill rows and return the number of backend calls. Zero means no authorized backend ran. */
    uint64 (*scan)(Oid table, TupleDesc descriptor, Tuplestorestate *rows, const Jsonb *work);
    const char *(*column_type)(Oid table, AttrNumber column);
    const char *(*bound_text)(Oid type, Datum value);
    Oid (*rpc_relation)(const char *name, ArrayType *groups, const char *column);
    Jsonb *(*rpc_predicates)(Oid table, const char *filter);
} PgDataProxyCoreApi;
typedef const PgDataProxyCoreApi *(*PgDataProxyCoreEntrypoint)(void);
extern PGDLLEXPORT const PgDataProxyCoreApi *pg_data_proxy_core(void);

#endif
