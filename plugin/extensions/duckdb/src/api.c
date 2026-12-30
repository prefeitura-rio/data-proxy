#include "postgres.h"
#include "pg_data_proxy_duckdb.h"
#include "access/relation.h"
#include "catalog/pg_type_d.h"
#include "executor/executor.h"
#include "fmgr.h"
#include "funcapi.h"
#include "lib/stringinfo.h"
#include "miscadmin.h"
#include "nodes/makefuncs.h"
#include "utils/array.h"
#include "utils/builtins.h"
#include "utils/fmgroids.h"
#include "utils/json.h"
#include "utils/lsyscache.h"
#include "utils/rel.h"

PG_FUNCTION_INFO_V1(pg_data_proxy_approx_count_distinct);

static pg_noreturn void invalid_filter(const char *message)
{
    ereport(ERROR, (errcode(ERRCODE_INVALID_PARAMETER_VALUE), errmsg("%s", message)));
}

/** Group output names must be unique and must not collide with the count column. */
static void check_group_name(const char *name, TupleDesc descriptor, int count)
{
    if (strcmp(name, "approx_count_distinct") == 0) {
        invalid_filter("invalid approximate count group");
    }
    for (int prior = 0; prior < count; prior++) {
        if (strcmp(NameStr(TupleDescAttr(descriptor, prior)->attname), name) == 0) {
            invalid_filter("duplicate group_by column");
        }
    }
}

/** Build the record contract and the aggregate request together, so handlers cannot choose output columns. */
static Jsonb *approximate_request(Relation relation, const char *column, ArrayType *groups, int precision,
                                  const char *filter, TupleDesc *descriptor)
{
    const int count = ArrayGetNItems(ARR_NDIM(groups), ARR_DIMS(groups));
    StringInfoData json;
    StringInfoData columns;
    ArrayIterator iterator = array_create_iterator(groups, 0, NULL);
    Datum group;
    bool isnull;
    int index = 0;
    *descriptor = CreateTemplateTupleDesc(count + 1);
    initStringInfo(&json);
    initStringInfo(&columns);
    appendStringInfoString(&json, "{\"operation\":\"aggregate\",\"aggregate\":{\"group_by\":[");
    while (array_iterate(iterator, &group, &isnull)) {
        const char *name;
        const FormData_pg_attribute *attribute;

        if (isnull) {
            invalid_filter("group_by cannot contain NULL");
        }
        name = TextDatumGetCString(group);
        attribute = TupleDescAttr(RelationGetDescr(relation), get_attnum(RelationGetRelid(relation), name) - 1);
        check_group_name(name, *descriptor, index);
        TupleDescCopyEntry(*descriptor, (AttrNumber)(index + 1), RelationGetDescr(relation), attribute->attnum);
        appendStringInfoString(&json, index == 0 ? "{\"column\":" : ",{\"column\":");
        escape_json(&json, name);
        appendStringInfoString(&json, ",\"output\":");
        escape_json(&json, name);
        appendStringInfoChar(&json, '}');
        appendStringInfoString(&columns, index == 0 ? "" : ",");
        appendStringInfoString(&columns, "{\"name\":");
        escape_json(&columns, name);
        appendStringInfoString(&columns, ",\"type\":");
        escape_json(&columns, format_type_with_typemod(attribute->atttypid, attribute->atttypmod));
        appendStringInfoChar(&columns, '}');
        index++;
    }
    array_free_iterator(iterator);
    TupleDescInitEntry(*descriptor, (AttrNumber)(count + 1), "approx_count_distinct", INT8OID, -1, 0);
    appendStringInfoString(&json, "],\"measures\":[{\"function\":\"approx_count_distinct\",\"column\":");
    escape_json(&json, column);
    appendStringInfo(&json,
                     ",\"output\":\"approx_count_distinct\",\"precision\":\"%d\"}]},\"columns\":[%s%s"
                     "{\"name\":\"approx_count_distinct\",\"type\":\"BIGINT\"}],\"predicates\":{\"exact\":",
                     precision, columns.data, count == 0 ? "" : ",");
    {
        Jsonb *predicates = duckdb_core()->rpc_predicates(RelationGetRelid(relation), filter);

        appendStringInfoString(&json, JsonbToCString(NULL, &predicates->root, (int)VARSIZE(predicates)));
    }
    appendStringInfoString(&json, ",\"hints\":[]}}");
    return DatumGetJsonbP(DirectFunctionCall1(jsonb_in, CStringGetDatum(json.data)));
}

/** Convert a checked native record to JSONB with PostgreSQL's type-aware serializer. */
static void approximate_results(ReturnSetInfo *result, TupleDesc descriptor, Tuplestorestate *rows)
{
    FmgrInfo convert;
    TupleTableSlot *slot = MakeSingleTupleTableSlot(BlessTupleDesc(descriptor), &TTSOpsMinimalTuple);

    fmgr_info(F_TO_JSONB, &convert);
    convert.fn_expr = (Node *)makeFuncExpr(F_TO_JSONB, JSONBOID, list_make1(makeNullConst(RECORDOID, -1, InvalidOid)),
                                           InvalidOid, InvalidOid, COERCE_EXPLICIT_CALL);
    tuplestore_rescan(rows);
    while (tuplestore_gettupleslot(rows, true, false, slot)) {
        Datum value = FunctionCall1Coll(&convert, InvalidOid, ExecFetchSlotHeapTupleDatum(slot));
        bool isnull = false;

        tuplestore_putvalues(result->setResult, result->setDesc, &value, &isnull);
        ExecClearTuple(slot);
    }
    ExecDropSingleTupleTableSlot(slot);
}

/** Shared RPC entry point. Policy and backend selection use exactly the FDW's owner-protected execution path. */
Datum pg_data_proxy_approx_count_distinct(PG_FUNCTION_ARGS)
{
    enum { DEFAULT_PRECISION = 14, MIN_PRECISION = 4, MAX_PRECISION = 21 };
    ReturnSetInfo *result = castNode(ReturnSetInfo, fcinfo->resultinfo);
    const int precision = PG_ARGISNULL(3) ? DEFAULT_PRECISION : PG_GETARG_INT32(3);
    Oid table;
    Relation relation;
    TupleDesc descriptor;
    const Jsonb *work;
    Tuplestorestate *rows;
    uint64 calls;
    ArrayType *groups;

    if (PG_ARGISNULL(0) || PG_ARGISNULL(1) || precision < MIN_PRECISION || precision > MAX_PRECISION) {
        invalid_filter("table, column and precision in 4..21 are required");
    }
    groups = PG_ARGISNULL(2) ? construct_empty_array(TEXTOID) : PG_GETARG_ARRAYTYPE_P(2);
    table = duckdb_core()->rpc_relation(text_to_cstring(PG_GETARG_TEXT_PP(0)), groups,
                                        text_to_cstring(PG_GETARG_TEXT_PP(1)));
    relation = relation_open(table, NoLock);
    work = approximate_request(relation, text_to_cstring(PG_GETARG_TEXT_PP(1)), groups, precision,
                               PG_ARGISNULL(4) ? NULL : text_to_cstring(PG_GETARG_TEXT_PP(4)), &descriptor);
    InitMaterializedSRF(fcinfo, MAT_SRF_USE_EXPECTED_DESC);
    rows = tuplestore_begin_heap(true, false, work_mem);
    calls = duckdb_core()->scan(table, descriptor, rows, work);
    if (calls == 0 && descriptor->natts == 1) {
        Datum zero = Int64GetDatum(0);
        bool isnull = false;

        tuplestore_putvalues(rows, descriptor, &zero, &isnull);
    }
    approximate_results(result, descriptor, rows);
    tuplestore_end(rows);
    relation_close(relation, NoLock);
    PG_RETURN_NULL();
}
