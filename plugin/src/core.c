#include "postgres.h"
#include "pg_data_proxy.h"
#include "pg_data_proxy_backend.h"
#include "utils/lsyscache.h"
#include "utils/fmgrprotos.h"
#include "utils/builtins.h"

const Cost pg_data_proxy_tuple_cost = 0.14;

/** Resolve source exactness through declarations, never engine type spellings. */
const char *pg_data_proxy_exact_column_type(Oid table, AttrNumber number)
{
    Var column = {.xpr = {.type = T_Var}, .varattno = number};
    Oid collation;

    get_atttypetypmodcoll(table, number, &column.vartype, &column.vartypmod, &collation);
    return pg_data_proxy_column_exact(table, &column) ? pg_data_proxy_column_type(&column) : NULL;
}

/** Authorization fields are immutable across the public services boundary. */
static pg_noreturn void protected_work(void)
{
    ereport(ERROR,
            (errcode(ERRCODE_INVALID_PARAMETER_VALUE), errmsg("scan work cannot replace protected request fields")));
}

/** Scan work may describe operations and outputs, never replace authorization or published references. */
static uint64 core_scan(Oid table, TupleDesc descriptor, Tuplestorestate *rows, const Jsonb *work)
{
    static const char *const protected[] = {"table", "sources", "policy", "options", "version", "request_id"};
    const List *reports;

    if (work != NULL) {
        Jsonb *copy = DatumGetJsonbPCopy(PointerGetDatum(work));

        for (size_t index = 0; index < lengthof(protected); index++) {
            if (!JB_ROOT_IS_OBJECT(copy) || DatumGetBool(DirectFunctionCall2(jsonb_exists, JsonbPGetDatum(copy),
                                                                             CStringGetTextDatum(protected[index])))) {
                protected_work();
            }
        }
    }
    reports = pg_data_proxy_table_scan(table, descriptor, rows, work);
    return (uint64)list_length(reports);
}

/** Backends load this versioned public entry point. No private core symbol belongs to the contract. */
const PgDataProxyCoreApi *pg_data_proxy_core(void)
{
    static const PgDataProxyCoreApi api = {
        PG_DATA_PROXY_CORE_ABI_VERSION,  (uint32)sizeof(PgDataProxyCoreApi), core_scan,
        pg_data_proxy_exact_column_type, pg_data_proxy_bound_text,           pg_data_proxy_rpc_relation,
        pg_data_proxy_rpc_predicates};
    return &api;
}
