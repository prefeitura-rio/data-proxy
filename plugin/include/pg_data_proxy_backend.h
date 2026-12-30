#ifndef PG_DATA_PROXY_BACKEND_API_H
#define PG_DATA_PROXY_BACKEND_API_H

#include "postgres.h"
#include "access/tupdesc.h"
#include "utils/jsonb.h"
#include "utils/errcodes.h"
#include "utils/tuplestore.h"

/** Libraries require the same PostgreSQL major version and the same ABI definition. */
enum { PG_DATA_PROXY_ABI_VERSION = 1 };

/** The core owns the request, descriptor and callback memory context. Backends own state.
 * Keep persistent allocations in that context, not an SPI procedure context.
 * The core supplies authorized policy and invokes callbacks as the extension owner. */
typedef struct PgDataProxyBackendScan {
    Jsonb *request;       /** Core-owned authorized request. */
    TupleDesc descriptor; /** Core-owned result contract. */
    void *state;          /** Backend-owned state in the callback memory context. */
} PgDataProxyBackendScan;

/** Register a C handler (internal) RETURNS internal that returns this routine.
 * Return static storage or allocate the routine in the caller memory context.
 * A versioned stream interface. Enforce policy, slices and every requested exact operation.
 * Raise PostgreSQL errors on failure. Honor cancellation and external-call timeouts.
 * Keep the entry point free of source reads. The core may inspect the API without executing scan. */
typedef struct PgDataProxyBackendRoutine {
    uint32 abi_version;                         /** Equal to PG_DATA_PROXY_ABI_VERSION. */
    uint32 struct_size;                         /** Equal to sizeof(PgDataProxyBackendRoutine). */
    void (*open)(PgDataProxyBackendScan *scan); /** Initialize state for this authorized request. */
    /** Append at most max_rows rows. Return true when another fetch may produce rows. */
    bool (*fetch)(const PgDataProxyBackendScan *scan, Tuplestorestate *rows, int max_rows);
    void (*close)(PgDataProxyBackendScan *scan); /** Release backend state and tolerate an empty state. */
} PgDataProxyBackendRoutine;

/** Source-only conveniences delegate errors and JSON operations to PostgreSQL. */
static inline pg_noreturn void pg_data_proxy_invalid_parameter(const char *message)
{
    ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE), errmsg("%s", message)));
}

static inline void pg_data_proxy_json_key(JsonbParseState **state, const char *name)
{
    JsonbValue key = {.type = jbvString, .val.string = {.len = (int)strlen(name), .val = pstrdup(name)}};

    pushJsonbValue(state, WJB_KEY, &key);
}

static inline void pg_data_proxy_json_string(JsonbParseState **state, const char *key, const char *text)
{
    JsonbValue value = {.type = jbvNull};

    if (text != NULL) {
        value.type = jbvString;
        value.val.string.len = (int)strlen(text);
        value.val.string.val = pstrdup(text);
    }
    if (key != NULL) {
        pg_data_proxy_json_key(state, key);
    }
    pushJsonbValue(state, key == NULL ? WJB_ELEM : WJB_VALUE, &value);
}

static inline JsonbValue *pg_data_proxy_json_get(JsonbContainer *object, const char *key, JsonbValue *result)
{
    return getKeyJsonValueFromContainer(object, key, (int)strlen(key), result);
}

static inline const char *pg_data_proxy_json_text(JsonbContainer *object, const char *key)
{
    JsonbValue value;

    if (pg_data_proxy_json_get(object, key, &value) == NULL || value.type != jbvString) {
        return NULL;
    }
    return pnstrdup(value.val.string.val, (size_t)value.val.string.len);
}

#endif
