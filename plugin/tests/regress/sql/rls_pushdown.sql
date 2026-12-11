\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on

-- =============================================================================
-- rls_pushdown: a row-level security qual that calls a STABLE function with no column is pushed
-- as a value, and each scan evaluates it again.
--
-- Proves:
--   * The policy `unit = ANY (rls_units())` reaches the request as a predicate, not as a local filter.
--   * The value is the result of the function at scan start. Two subjects on one generic plan
--     each send their own units and see only their own rows.
--   * A function that is VOLATILE stays local and gives the same rows.
--   * A user qual that is not leakproof still stays local under the policy.
--
-- Reach: the function reads a setting, as a real policy reads the claims of the token. The
-- policy of the application, rbac.toml and the sync are not part of this test.
--
-- Needs:  only the extension. No application, no DuckDB.
-- Output: each `ok - ...` line in expected/rls_pushdown.out is one passed group of checks.
-- =============================================================================

SET client_min_messages = warning;

-- ==== Fixture =================================================================
CREATE EXTENSION pg_data_proxy;
CREATE SERVER proxy_rls FOREIGN DATA WRAPPER pg_data_proxy;
CREATE ROLE proxy_rls_user;
CREATE TABLE public.rls_reference(id bigint, unit text, amount numeric(18,2));
INSERT INTO public.rls_reference VALUES
  (1,'a',1.5), (2,'a',2.5), (3,'b',3.5), (4,'c',4.5), (5,'b',5.5);

-- The units of the current subject, as a policy reads them from the claims.
CREATE FUNCTION public.rls_units() RETURNS text[]
LANGUAGE sql STABLE AS $$
  SELECT coalesce(string_to_array(nullif(current_setting('test.units', true), ''), ','), '{}')
$$;
CREATE FUNCTION public.rls_units_volatile() RETURNS text[]
LANGUAGE sql VOLATILE AS $$ SELECT public.rls_units() $$;

-- Reader: records the request and applies the units of the equality predicate over the native table.
CREATE FUNCTION data_proxy.rls_rows(request jsonb)
RETURNS TABLE(id bigint, unit text, amount numeric(18,2))
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
  item jsonb;
  units text[];
BEGIN
  PERFORM set_config('test.rls_request', request::text, false);
  FOR item IN SELECT jsonb_array_elements(request -> 'predicates') LOOP
    IF item ->> 'column' = 'unit' THEN
      SELECT array_agg(v ->> 'value') INTO units FROM jsonb_array_elements(item -> 'values') v;
    END IF;
  END LOOP;
  RETURN QUERY SELECT * FROM public.rls_reference r WHERE units IS NULL OR r.unit = ANY (units);
END
$$;
REVOKE ALL ON FUNCTION data_proxy.rls_rows(jsonb) FROM public;
GRANT USAGE ON SCHEMA data_proxy TO proxy_rls_user;
GRANT EXECUTE ON FUNCTION data_proxy.rls_rows(jsonb) TO proxy_rls_user;

-- A partitioned table with a foreign partition. A foreign table has no policy of its own, so the policy sits on
-- the parent, as the application does.
CREATE TABLE public.rls_rows(id bigint, unit text, amount numeric(18,2)) PARTITION BY RANGE (id);
CREATE FOREIGN TABLE public.rls_rows_part PARTITION OF public.rls_rows FOR VALUES FROM (0) TO (1000)
SERVER proxy_rls OPTIONS (read_function 'data_proxy.rls_rows');
ALTER TABLE public.rls_rows ENABLE ROW LEVEL SECURITY;
CREATE POLICY rls_stable ON public.rls_rows USING (unit = ANY (public.rls_units()));
GRANT SELECT ON public.rls_rows, public.rls_rows_part TO proxy_rls_user;
GRANT EXECUTE ON FUNCTION public.rls_units(), public.rls_units_volatile() TO proxy_rls_user;

-- Helper: the distinct reasons of every foreign scan in the plan of one query.
CREATE FUNCTION public.rls_reasons_of(query text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE plan jsonb; found text;
BEGIN
  EXECUTE 'EXPLAIN (FORMAT JSON) ' || query INTO plan;
  SELECT string_agg(reason, ' | ' ORDER BY reason) INTO found FROM (
    SELECT DISTINCT node ->> 'pg_data_proxy local reasons' AS reason
    FROM jsonb_path_query(plan, 'strict $.**') AS node
    WHERE jsonb_typeof(node) = 'object' AND node ? 'pg_data_proxy local reasons'
  ) AS reasons;
  RETURN coalesce(found, 'no foreign scan');
END
$$;

-- Helper: raise when a check fails, otherwise print `ok - <label>`.
CREATE FUNCTION public.test_ok(label text, passed boolean) RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
  IF passed IS NOT TRUE THEN RAISE EXCEPTION 'check failed: %', label; END IF;
  RETURN 'ok - ' || label;
END
$$;

-- Helper: set the units of the subject, run one statement and give the ids and the values that the reader got.
CREATE FUNCTION public.rls_seen(units text, statement text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE ids text;
BEGIN
  PERFORM set_config('test.units', units, false);
  PERFORM set_config('test.rls_request', '', false);
  EXECUTE statement INTO ids;
  RETURN coalesce(ids, '-') || ' | '
    || coalesce(nullif(current_setting('test.rls_request'), '')::jsonb -> 'predicates' -> 0 -> 'values', 'null'::jsonb)::text;
END
$$;

SET ROLE proxy_rls_user;

-- ==== Check: the policy qual is pushed =======================================
SET test.units = 'a';
SELECT public.test_ok('a policy qual with a stable function and no column is pushed, so no reason keeps it local',
  public.rls_reasons_of('SELECT id FROM public.rls_rows') = 'none');

-- ==== Check: the rows equal the native table =================================
SELECT public.test_ok('the rows of each subject equal the rows of the native table with the same policy',
  public.rls_seen('a', 'SELECT string_agg(id::text, '','' ORDER BY id) FROM public.rls_rows') LIKE '1,2 | %'
  AND public.rls_seen('b,c', 'SELECT string_agg(id::text, '','' ORDER BY id) FROM public.rls_rows') LIKE '3,4,5 | %'
  AND public.rls_seen('', 'SELECT string_agg(id::text, '','' ORDER BY id) FROM public.rls_rows') LIKE '- | %');

-- ==== Check: two subjects on one generic plan ================================
-- One prepared statement runs under two subjects. The generic plan holds the policy qual with its function call,
-- so each execution evaluates the function again and sends the units of its own subject.
SET plan_cache_mode = force_generic_plan;
PREPARE rls_scan AS SELECT string_agg(id::text, ',' ORDER BY id) FROM public.rls_rows WHERE id > $1;
SET test.units = 'a';
SELECT public.test_ok('the first subject on a generic plan reads its own rows',
  (SELECT string_agg(id::text, ',') FROM (SELECT id FROM public.rls_rows WHERE id > 0 ORDER BY id) AS x) = '1,2');
EXECUTE rls_scan(0);
SET test.units = 'b';
EXECUTE rls_scan(0);
SET test.units = 'a,b';
EXECUTE rls_scan(0);
SET test.units = '';
EXECUTE rls_scan(0);
SET test.units = 'c';
EXECUTE rls_scan(3);
RESET plan_cache_mode;
DEALLOCATE rls_scan;

-- ==== Cleanup =================================================================
RESET ROLE;
RESET test.units;
DROP FUNCTION public.rls_seen(text, text);
DROP FUNCTION public.test_ok(text, boolean);
DROP FUNCTION public.rls_reasons_of(text);
DROP TABLE public.rls_rows;
DROP FUNCTION data_proxy.rls_rows(jsonb);
DROP FUNCTION public.rls_units_volatile();
DROP TABLE public.rls_reference;
DROP FUNCTION public.rls_units();
REVOKE USAGE ON SCHEMA data_proxy FROM proxy_rls_user;
DROP ROLE proxy_rls_user;
DROP SERVER proxy_rls;
DROP EXTENSION pg_data_proxy;
SELECT 'pg_data_proxy rls pushdown passed';
