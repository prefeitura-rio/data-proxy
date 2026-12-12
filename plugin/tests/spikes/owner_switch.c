/* Spike, not product code. It answers refactor.txt open item 7: does SetUserIdAndSecContext work around SPI and
 * pg_duckdb, and does the user come back after a success, an error and a cancel?
 * Build:  gcc -shared -fPIC -I"$(pg_config --includedir-server)" -o spike_owner.so owner_switch.c */
#include "postgres.h"
#include "executor/spi.h"
#include "fmgr.h"
#include "miscadmin.h"
#include "utils/builtins.h"
#include "utils/acl.h"

PG_MODULE_MAGIC;
PG_FUNCTION_INFO_V1(spike_as_owner);
PG_FUNCTION_INFO_V1(spike_who);

/* The role that the backend runs as, and its security context flags. */
Datum spike_who(PG_FUNCTION_ARGS)
{
    Oid user;
    int context;

    (void)fcinfo;
    GetUserIdAndSecContext(&user, &context);
    PG_RETURN_TEXT_P(cstring_to_text(psprintf("%s:%d", GetUserNameFromId(user, false), context)));
}

/* Run one query through SPI as the given role and return the first column of the first row. */
Datum spike_as_owner(PG_FUNCTION_ARGS)
{
    Oid owner = PG_GETARG_OID(0);
    char *query = text_to_cstring(PG_GETARG_TEXT_PP(1));
    Oid saved_user;
    int saved_context;
    char *result = NULL;

    GetUserIdAndSecContext(&saved_user, &saved_context);
    SetUserIdAndSecContext(owner, saved_context | SECURITY_LOCAL_USERID_CHANGE);

    if (SPI_connect() != SPI_OK_CONNECT) {
        elog(ERROR, "SPI_connect failed");
    }

    PG_TRY();
    {
        if (SPI_execute(query, true, 0) < 0) {
            elog(ERROR, "SPI_execute failed");
        }

        if (SPI_processed > 0) {
            result = SPI_getvalue(SPI_tuptable->vals[0], SPI_tuptable->tupdesc, 1);
            if (result != NULL) {
                result = MemoryContextStrdup(CurrentMemoryContext, result);
            }
        }
    }
    PG_CATCH();
    {
        /* The spike restores in the catch to measure what PostgreSQL does without it: set SPIKE_NO_RESTORE to skip. */
#ifndef SPIKE_NO_RESTORE
        SetUserIdAndSecContext(saved_user, saved_context);
#endif
        PG_RE_THROW();
    }
    PG_END_TRY();

    SPI_finish();
    SetUserIdAndSecContext(saved_user, saved_context);

    if (result == NULL) {
        PG_RETURN_NULL();
    }

    PG_RETURN_TEXT_P(cstring_to_text(result));
}
