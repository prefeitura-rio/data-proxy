#include "postgres.h"
#include "commands/trigger.h"
#include "executor/spi.h"
#include "fmgr.h"
#include "utils/inval.h"

PG_FUNCTION_INFO_V1(pg_data_proxy_invalidate_backends);

/** Preserve an internal SPI failure instead of silently retaining stale plans. */
static pg_noreturn void invalidation_failed(void)
{
    elog(ERROR, "backend invalidation SPI operation failed");
}

/** Invalidate cached foreign-table plans through PostgreSQL relcache messages. */
static void invalidate_foreign_tables(void)
{
    const int attribute = 1;

    if (SPI_connect() != SPI_OK_CONNECT) {
        invalidation_failed();
    }
    if (SPI_execute("SELECT t.ftrelid FROM pg_foreign_table t "
                    "JOIN pg_foreign_server s ON s.oid = t.ftserver "
                    "JOIN pg_foreign_data_wrapper w ON w.oid = s.srvfdw WHERE w.fdwname = 'pg_data_proxy'",
                    true, 0) != SPI_OK_SELECT) {
        invalidation_failed();
    }
    for (uint64 index = 0; index < SPI_processed; index++) {
        bool isnull;
        const Datum relation = SPI_getbinval(SPI_tuptable->vals[index], SPI_tuptable->tupdesc, attribute, &isnull);

        if (!isnull) {
            CacheInvalidateRelcacheByRelid(DatumGetObjectId(relation));
        }
    }
    SPI_finish();
}

/** Only a registry statement trigger may request invalidation. */
Datum pg_data_proxy_invalidate_backends(PG_FUNCTION_ARGS)
{
    if (!CALLED_AS_TRIGGER(fcinfo)) {
        elog(ERROR, "backend invalidation requires a registry trigger");
    }
    invalidate_foreign_tables();
    PG_RETURN_POINTER(NULL);
}
