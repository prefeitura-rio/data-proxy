\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on

-- =============================================================================
-- duckdb: the scan reads real DuckDB values through pg_duckdb.
--
-- Proves:
--   * A reader that queries DuckDB returns typed rows: bigint, numeric, VARIANT as jsonb,
--     timestamp, NULLs and nested values.
--   * A local predicate over jsonb filters after the scan.
--   * Invalid JSON from DuckDB fails with 22P02 and leaves the backend usable.
--   * duckdb.force_execution = on is rejected at once with XX000 (3 statements), and an
--     unrelated forced DuckDB query still works. Forced execution once ignored cancel.
--   * EXPLAIN ANALYZE, generic prepared statements and a changing subject work. A
--     prepared statement reads the subject again on each execution.
--   * EXPLAIN never runs the reader, with the real pg_duckdb planner hook.
--
-- Needs:  pg_duckdb. No application.
-- Output: each `ok - ...` line in expected/duckdb.out is one passed check.
--         `expect SQLSTATE ...` marks the errors that the test provokes on purpose.
--         The numbers 2, 1, 0, 1, 0, 3 are prepared-statement counts, with a label above each.
-- =============================================================================

SET client_min_messages = warning;

-- ==== Fixture =================================================================
CREATE EXTENSION pg_data_proxy;
\getenv regression_input PG_ABS_SRCDIR
\ir :regression_input/fixtures/sdk.sql
CREATE SERVER proxy_runtime FOREIGN DATA WRAPPER pg_data_proxy;
CREATE ROLE proxy_runtime_reader;

-- Helper: raise when a check fails, otherwise print `ok - <label>`.
CREATE FUNCTION public.test_ok(label text, passed boolean) RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
  IF passed IS NOT TRUE THEN RAISE EXCEPTION 'check failed: %', label; END IF;
  RETURN 'ok - ' || label;
END
$$;

-- DuckDB table with 3 rows: full values, all NULLs, and a negative amount with a list.
\o /dev/null
SELECT duckdb.raw_query($duck$
  CREATE TABLE fdw_runtime(id BIGINT, amount DECIMAL(8,2), payload VARIANT, stamp TIMESTAMP);
  INSERT INTO fdw_runtime VALUES
    (1, 12.50, {'label':'á','items':[1,NULL]}::VARIANT, TIMESTAMP '2026-01-02 03:04:05'),
    (2, NULL, NULL, NULL),
    (3, -4.25, [1,2]::VARIANT, TIMESTAMP '2026-02-03 04:05:06');
$duck$);
\o

-- Reader: queries DuckDB under the current subject, never under a cached claim.
-- Subjects: all = every row, denied or missing = none, planning-must-not-execute = error,
-- invalid-json = a value that is not JSON, any other = row 2 only.
CREATE FUNCTION backends.runtime_scan(request jsonb)
RETURNS SETOF record
LANGUAGE plpgsql STABLE SET search_path = pg_catalog AS $$
DECLARE
  subject text := current_setting('request.jwt.claims', true)::jsonb ->> 'sub';
  item record;
BEGIN
  PERFORM data_proxy.sdk_capture('test.duckdb_request', request);
  PERFORM data_proxy.sdk_plain_request('test.duckdb_request');
  IF subject = 'planning-must-not-execute' THEN
    RAISE EXCEPTION 'executor ran during planning';
  END IF;
  IF subject IS NULL OR subject = 'denied' THEN
    RETURN;
  END IF;
  -- pg_duckdb needs a literal query during planning to resolve result types.
  FOR item IN EXECUTE format($query$
    SELECT r['id']::bigint AS id, r['amount']::numeric AS amount,
      r['payload']::text AS payload, r['stamp']::timestamp AS stamp
    FROM duckdb.query(%L) AS r
  $query$, format(
    'SELECT id, amount, CASE WHEN %L = ''invalid-json'' THEN CAST(to_json(''NaN''::DOUBLE) AS VARCHAR) '
    'ELSE CAST(to_json(payload) AS VARCHAR) END AS payload, stamp '
    'FROM fdw_runtime WHERE %L = ''all'' OR id = 2', subject, subject
  )) LOOP
    RETURN NEXT ROW(item.id, item.amount, item.payload::jsonb, item.stamp);
  END LOOP;
END
$$;
REVOKE ALL ON FUNCTION backends.runtime_scan(jsonb) FROM public;
GRANT USAGE ON SCHEMA data_proxy TO proxy_runtime_reader;
CREATE FOREIGN TABLE public.fdw_runtime(id bigint, amount numeric, payload jsonb, stamp timestamp)
SERVER proxy_runtime OPTIONS (backends 'runtime_scan');
DO $$ BEGIN PERFORM data_proxy.sdk_bind('public.fdw_runtime', 'backends.runtime_scan(jsonb)'); END $$;
GRANT SELECT ON public.fdw_runtime TO proxy_runtime_reader;


-- ==== Check: typed values =====================================================
SET request.jwt.claims = '{"sub":"all"}';
SELECT public.test_ok('DuckDB rows come back typed: 3 rows and amounts that sum to 8.25',
  count(*) = 3 AND sum(amount) = 8.25) FROM public.fdw_runtime;
SELECT public.test_ok('a nested VARIANT becomes jsonb and a timestamp keeps its value',
  payload = '{"label":"á","items":[1,null]}'::jsonb
  AND stamp = timestamp '2026-01-02 03:04:05')
FROM public.fdw_runtime WHERE id = 1;
SELECT public.test_ok('a row of NULLs stays NULL',
  amount IS NULL AND payload IS NULL AND stamp IS NULL)
FROM public.fdw_runtime WHERE id = 2;
SELECT public.test_ok('a local predicate on jsonb filters after the scan',
  count(*) = 1 AND min(id) = 3)
FROM public.fdw_runtime WHERE amount < 0 AND payload ->> 0 = '1';


-- ==== Check: invalid JSON from DuckDB =========================================
-- Invalid JSON from the real engine must fail and leave the backend usable.
SET request.jwt.claims = '{"sub":"invalid-json"}';
\set VERBOSITY sqlstate
\set ON_ERROR_STOP off
\echo expect SQLSTATE 22P02 (invalid_text_representation) for the invalid JSON:
SELECT count(*) FROM public.fdw_runtime;
\set ON_ERROR_STOP on
\set VERBOSITY default
SET request.jwt.claims = '{"sub":"all"}';
SELECT public.test_ok('the backend is usable after the conversion error', count(*) = 3) FROM public.fdw_runtime;


-- ==== Check: forced DuckDB execution is rejected ==============================
-- Forced DuckDB execution made the backend ignore cancellation and termination.
-- pg_duckdb plans first, so the FDW rejects the scan while DuckDB starts it and
-- pg_duckdb reports the failure as XX000. Each statement must fail at once.
SET duckdb.force_execution = on;
\set VERBOSITY sqlstate
\set ON_ERROR_STOP off
\echo expect SQLSTATE XX000 three times (count, group by, explain analyze):
SELECT count(*) FROM public.fdw_runtime;
SELECT id, count(*) FROM public.fdw_runtime GROUP BY id;
EXPLAIN (ANALYZE, COSTS OFF) SELECT count(*) FROM public.fdw_runtime;
\set ON_ERROR_STOP on
\set VERBOSITY default
-- A helper function cannot run under forced execution, so psql tests the result.
SELECT (SELECT count(*) FROM duckdb.query('SELECT 1 AS id') AS r) = 1 AS forced_query_works \gset
\if :forced_query_works
  \echo ok - an unrelated forced DuckDB query still works
\else
  \echo not ok - an unrelated forced DuckDB query failed
  \quit 1
\endif
SET duckdb.force_execution = off;
SELECT public.test_ok('the scan works again after forced execution is off', count(*) = 3) FROM public.fdw_runtime;


-- ==== Check: EXPLAIN ANALYZE and prepared statements ==========================
-- Nested DuckDB reads must execute under a SELECT portal, not the outer EXPLAIN.
\o /dev/null
EXPLAIN (ANALYZE, FORMAT JSON) SELECT id FROM public.fdw_runtime WHERE id > 1;
\o
\echo ok - EXPLAIN ANALYZE runs the nested DuckDB read

SET plan_cache_mode = force_generic_plan;
PREPARE runtime_filter(bigint) AS SELECT count(*) FROM public.fdw_runtime WHERE id > $1;
\echo generic plan, id > 1 counts 2 rows
EXECUTE runtime_filter(1);
\echo generic plan, id > 2 counts 1 row
EXECUTE runtime_filter(2);
\echo generic plan, id > NULL counts 0 rows
EXECUTE runtime_filter(NULL);
DEALLOCATE runtime_filter;
RESET plan_cache_mode;
SET ROLE proxy_runtime_reader;
PREPARE runtime_subject AS SELECT count(*) FROM public.fdw_runtime;
SET request.jwt.claims = '{"sub":"restricted"}';
\echo prepared statement as subject "restricted" counts 1 row
EXECUTE runtime_subject;
SET request.jwt.claims = '{"sub":"denied"}';
\echo prepared statement as subject "denied" counts 0 rows
EXECUTE runtime_subject;
SET request.jwt.claims = '{"sub":"all"}';
\echo prepared statement as subject "all" counts 3 rows
EXECUTE runtime_subject;
DEALLOCATE runtime_subject;
RESET ROLE;


-- ==== Check: EXPLAIN does not run the reader ==================================
-- Prove that the real pg_duckdb planner hook does not turn EXPLAIN into execution.
DO $$
DECLARE
  plan jsonb;
BEGIN
  PERFORM set_config('request.jwt.claims', '{"sub":"planning-must-not-execute"}', true);
  EXECUTE 'EXPLAIN (FORMAT JSON) SELECT * FROM public.fdw_runtime' INTO plan;
  IF plan -> 0 -> 'Plan' ->> 'Node Type' <> 'Foreign Scan'
    OR (plan -> 0 -> 'Plan' ->> 'Plan Rows')::bigint <> 1000 THEN
    RAISE EXCEPTION 'unexpected foreign plan: %', plan;
  END IF;
END
$$;
\echo ok - EXPLAIN plans a Foreign Scan of 1000 rows and does not run the reader

-- ==== Cleanup =================================================================

DROP FOREIGN TABLE public.fdw_runtime;
DROP FUNCTION backends.runtime_scan(jsonb);
REVOKE USAGE ON SCHEMA data_proxy FROM proxy_runtime_reader;
DROP ROLE proxy_runtime_reader;
DROP SERVER proxy_runtime;
DROP EXTENSION pg_data_proxy;
DROP FUNCTION public.test_ok(text, boolean);
\o /dev/null
SELECT duckdb.raw_query('DROP TABLE fdw_runtime');
\o
SELECT 'pg_data_proxy DuckDB bridge passed';
