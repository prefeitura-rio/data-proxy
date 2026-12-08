\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
SET client_min_messages = warning;
CREATE EXTENSION pg_data_proxy;
CREATE SERVER proxy_runtime FOREIGN DATA WRAPPER pg_data_proxy;
CREATE ROLE proxy_runtime_reader;
\o /dev/null
SELECT duckdb.raw_query($duck$
  CREATE TABLE fdw_runtime(id BIGINT, amount DECIMAL(8,2), payload VARIANT, stamp TIMESTAMP);
  INSERT INTO fdw_runtime VALUES
    (1, 12.50, {'label':'á','items':[1,NULL]}::VARIANT, TIMESTAMP '2026-01-02 03:04:05'),
    (2, NULL, NULL, NULL),
    (3, -4.25, [1,2]::VARIANT, TIMESTAMP '2026-02-03 04:05:06');
$duck$);
\o

-- Read real DuckDB values under the current subject, never under a cached claim.
CREATE FUNCTION data_proxy.runtime_scan(request jsonb)
RETURNS TABLE(id bigint, amount numeric, payload text, stamp timestamp)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
  subject text := current_setting('request.jwt.claims', true)::jsonb ->> 'sub';
BEGIN
  IF (request - 'predicates') IS DISTINCT FROM '{"operation":"scan"}'::jsonb THEN
    RAISE EXCEPTION 'unexpected internal request';
  END IF;
  IF subject = 'planning-must-not-execute' THEN
    RAISE EXCEPTION 'executor ran during planning';
  END IF;
  IF subject IS NULL OR subject = 'denied' THEN
    RETURN;
  END IF;
  -- pg_duckdb needs a literal query during planning to resolve result types.
  RETURN QUERY EXECUTE format($query$
    SELECT r['id']::bigint, r['amount']::numeric,
      r['payload']::text, r['stamp']::timestamp
    FROM duckdb.query(%L) AS r
  $query$, format(
    'SELECT id, amount, CASE WHEN %L = ''invalid-json'' THEN CAST(to_json(''NaN''::DOUBLE) AS VARCHAR) '
    'ELSE CAST(to_json(payload) AS VARCHAR) END AS payload, stamp '
    'FROM fdw_runtime WHERE %L = ''all'' OR id = 2', subject, subject
  ));
END
$$;
REVOKE ALL ON FUNCTION data_proxy.runtime_scan(jsonb) FROM public;
GRANT USAGE ON SCHEMA data_proxy TO proxy_runtime_reader;
GRANT EXECUTE ON FUNCTION data_proxy.runtime_scan(jsonb) TO proxy_runtime_reader;
CREATE FOREIGN TABLE public.fdw_runtime(id bigint, amount numeric, payload jsonb, stamp timestamp)
SERVER proxy_runtime OPTIONS (read_function 'data_proxy.runtime_scan');
GRANT SELECT ON public.fdw_runtime TO proxy_runtime_reader;

SET request.jwt.claims = '{"sub":"all"}';
SELECT count(*) = 3 AND sum(amount) = 8.25 AS typed_scan FROM public.fdw_runtime;
SELECT payload = '{"label":"á","items":[1,null]}'::jsonb
  AND stamp = timestamp '2026-01-02 03:04:05' AS nested_variant
FROM public.fdw_runtime WHERE id = 1;
SELECT amount IS NULL AND payload IS NULL AND stamp IS NULL AS null_values
FROM public.fdw_runtime WHERE id = 2;
SELECT count(*) = 1 AND min(id) = 3 AS local_predicate
FROM public.fdw_runtime WHERE amount < 0 AND payload ->> 0 = '1';

-- Invalid JSON from the real engine must fail and leave the backend usable.
SET request.jwt.claims = '{"sub":"invalid-json"}';
\set VERBOSITY sqlstate
\set ON_ERROR_STOP off
SELECT count(*) FROM public.fdw_runtime;
\set ON_ERROR_STOP on
\set VERBOSITY default
SET request.jwt.claims = '{"sub":"all"}';
SELECT count(*) = 3 AS after_conversion_error FROM public.fdw_runtime;

-- Forced DuckDB execution made the backend ignore cancellation and termination.
-- pg_duckdb plans first, so the FDW rejects the scan while DuckDB starts it and
-- pg_duckdb reports the failure as XX000. Each statement must fail at once.
SET duckdb.force_execution = on;
\set VERBOSITY sqlstate
\set ON_ERROR_STOP off
SELECT count(*) FROM public.fdw_runtime;
SELECT id, count(*) FROM public.fdw_runtime GROUP BY id;
EXPLAIN (ANALYZE, COSTS OFF) SELECT count(*) FROM public.fdw_runtime;
\set ON_ERROR_STOP on
\set VERBOSITY default
SELECT (SELECT count(*) FROM duckdb.query('SELECT 1 AS id') AS r) = 1 AS unrelated_forced_query;
SET duckdb.force_execution = off;
SELECT count(*) = 3 AS scan_after_forced_rejection FROM public.fdw_runtime;

-- Nested DuckDB reads must execute under a SELECT portal, not the outer EXPLAIN.
\o /dev/null
EXPLAIN (ANALYZE, FORMAT JSON) SELECT id FROM public.fdw_runtime WHERE id > 1;
\o

SET plan_cache_mode = force_generic_plan;
PREPARE runtime_filter(bigint) AS SELECT count(*) FROM public.fdw_runtime WHERE id > $1;
EXECUTE runtime_filter(1);
EXECUTE runtime_filter(2);
EXECUTE runtime_filter(NULL);
DEALLOCATE runtime_filter;
RESET plan_cache_mode;
SET ROLE proxy_runtime_reader;
PREPARE runtime_subject AS SELECT count(*) FROM public.fdw_runtime;
SET request.jwt.claims = '{"sub":"restricted"}';
EXECUTE runtime_subject;
SET request.jwt.claims = '{"sub":"denied"}';
EXECUTE runtime_subject;
SET request.jwt.claims = '{"sub":"all"}';
EXECUTE runtime_subject;
DEALLOCATE runtime_subject;
RESET ROLE;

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

DROP FOREIGN TABLE public.fdw_runtime;
DROP FUNCTION data_proxy.runtime_scan(jsonb);
REVOKE USAGE ON SCHEMA data_proxy FROM proxy_runtime_reader;
DROP ROLE proxy_runtime_reader;
DROP SERVER proxy_runtime;
DROP EXTENSION pg_data_proxy;
\o /dev/null
SELECT duckdb.raw_query('DROP TABLE fdw_runtime');
\o
SELECT 'pg_data_proxy DuckDB bridge passed';
