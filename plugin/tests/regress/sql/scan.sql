\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on

-- =============================================================================
-- scan: a foreign table returns rows from a registered SQL backend, per subject.
--
-- Proves:
--   * A scan returns every row that the reader returns, with NULLs intact.
--   * PostgreSQL filters rows locally, also with prepared generic plans.
--   * The planner never runs the reader (EXPLAIN is safe) and estimates 1000 rows.
--   * The subject in request.jwt.claims decides the rows: all, restricted, denied.
--   * A prepared statement reads the subject again on each execution.
--   * The caller needs table SELECT, not direct backend EXECUTE.
--   * A nested loop rescans the foreign table and returns every row each time.
--
-- Needs:  only the extension. No application, no DuckDB.
-- Output: each `ok - ...` line in expected/scan.out is one passed check.
-- =============================================================================

SET client_min_messages = warning;

-- ==== Fixture ================================================================

CREATE EXTENSION pg_data_proxy;
\getenv regression_input PG_ABS_SRCDIR
\ir :regression_input/fixtures/sdk.sql
CREATE SERVER pg_data_proxy_test FOREIGN DATA WRAPPER pg_data_proxy;
CREATE ROLE proxy_test_reader;

-- Helper: raise when a check fails, otherwise print `ok - <label>`.
CREATE FUNCTION data_proxy.test_ok(label text, passed boolean) RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
  IF passed IS NOT TRUE THEN
    RAISE EXCEPTION 'check failed: %', label;
  END IF;
  RETURN 'ok - ' || label;
END
$$;

-- Return fixture rows according to the current request subject.
CREATE FUNCTION backends.test_scan(request jsonb)
RETURNS SETOF record LANGUAGE plpgsql STABLE
SET search_path = pg_catalog AS $$
DECLARE
  subject text := current_setting('request.jwt.claims', true)::jsonb ->> 'sub';
BEGIN
  IF request ->> 'version' <> '1' OR request ->> 'operation' <> 'scan'
    OR request -> 'policy' <> '{"all":true}'::jsonb OR request ? 'predicates' THEN
    RAISE EXCEPTION 'unexpected request: %', request;
  END IF;
  IF subject = 'planning-must-not-execute' THEN
    RAISE EXCEPTION 'executor ran during planning';
  END IF;
  IF subject = 'denied' OR subject IS NULL THEN
    RETURN;
  END IF;
  RETURN QUERY SELECT * FROM (VALUES (1::bigint, 'first'::text), (2::bigint, NULL::text), (3::bigint, 'last'::text)) AS rows(id, payload)
    WHERE subject = 'all' OR rows.id = 2;
END
$$;
REVOKE ALL ON FUNCTION backends.test_scan(jsonb) FROM public;
GRANT USAGE ON SCHEMA data_proxy TO proxy_test_reader;
CREATE FOREIGN TABLE public.fdw_rows(id bigint, payload text)
SERVER pg_data_proxy_test OPTIONS (backends 'test_scan');
DO $$ BEGIN PERFORM data_proxy.sdk_bind('public.fdw_rows', 'backends.test_scan(jsonb)'); END $$;
GRANT SELECT ON public.fdw_rows TO proxy_test_reader;

-- ==== Check: unprivileged rows, local filters, prepared plans, planner ======

-- Checks results and planner safety without depending on formatted EXPLAIN text.
CREATE FUNCTION data_proxy.test_assert_scan() RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
  value jsonb;
  plan jsonb;
  total bigint;
BEGIN
  SELECT jsonb_agg(to_jsonb(r) ORDER BY id) INTO value FROM public.fdw_rows AS r;
  IF value <> '[{"id":1,"payload":"first"},{"id":2,"payload":null},{"id":3,"payload":"last"}]'::jsonb THEN
    RAISE EXCEPTION 'unexpected scan: %', value;
  END IF;
  SELECT jsonb_agg(id ORDER BY id) INTO value FROM public.fdw_rows WHERE id > 1 AND payload IS NOT NULL;
  IF value <> '[3]'::jsonb THEN
    RAISE EXCEPTION 'local filtering failed: %', value;
  END IF;
  PERFORM set_config('plan_cache_mode', 'force_generic_plan', true);
  EXECUTE 'PREPARE local_filter(bigint) AS SELECT count(*) FROM public.fdw_rows WHERE id > $1';
  EXECUTE 'EXECUTE local_filter(1)' INTO total;
  IF total <> 2 THEN
    RAISE EXCEPTION 'generic local filter failed: %', total;
  END IF;
  EXECUTE 'EXECUTE local_filter(2)' INTO total;
  IF total <> 1 THEN
    RAISE EXCEPTION 'changed parameter failed: %', total;
  END IF;
  EXECUTE 'EXECUTE local_filter(NULL)' INTO total;
  IF total <> 0 THEN
    RAISE EXCEPTION 'NULL parameter failed: %', total;
  END IF;
  EXECUTE 'DEALLOCATE local_filter';
  PERFORM set_config('request.jwt.claims', '{"sub":"planning-must-not-execute"}', true);
  EXECUTE 'EXPLAIN (FORMAT JSON) SELECT * FROM public.fdw_rows' INTO plan;
  PERFORM set_config('request.jwt.claims', '{"sub":"all"}', true);
  IF (plan -> 0 -> 'Plan' ->> 'Plan Rows')::bigint <> 1000 THEN
    RAISE EXCEPTION 'unexpected public planner estimate: %', plan;
  END IF;
  IF plan -> 0 -> 'Plan' ->> 'Node Type' <> 'Foreign Scan' THEN
    RAISE EXCEPTION 'missing foreign scan: %', plan;
  END IF;
END
$$;
SET request.jwt.claims = '{"sub":"all"}';
DO $$ BEGIN PERFORM data_proxy.test_assert_scan(); END $$;
\echo ok - a full scan keeps every row and NULL, and a local filter removes rows
\echo ok - generic prepared filters rebind NULL and changed parameters
\echo ok - EXPLAIN does not run the backend and plans a foreign scan of 1000 rows

-- ==== Check: the subject decides the rows ====================================

SET ROLE proxy_test_reader;
SELECT data_proxy.test_ok('subject "all" sees three rows',
  count(*) = 3) FROM public.fdw_rows;

SET request.jwt.claims = '{"sub":"restricted"}';
SELECT data_proxy.test_ok('subject "restricted" sees only row 2',
  count(*) = 1 AND min(id) = 2) FROM public.fdw_rows;

SET request.jwt.claims = '{"sub":"denied"}';
SELECT data_proxy.test_ok('subject "denied" sees no rows',
  count(*) = 0) FROM public.fdw_rows;

-- A prepared statement must read the subject on each execution.
SET request.jwt.claims = '{"sub":"all"}';
PREPARE changing_subject AS SELECT count(*) FROM public.fdw_rows;
\echo prepared statement as subject "all" counts 3 rows
EXECUTE changing_subject;
SET request.jwt.claims = '{"sub":"denied"}';
\echo same prepared statement as subject "denied" counts 0 rows
EXECUTE changing_subject;
DEALLOCATE changing_subject;
RESET ROLE;

-- The caller needs table SELECT, never direct access to the private backend.
SET request.jwt.claims = '{"sub":"all"}';
SET ROLE proxy_test_reader;
DO $$ BEGIN
  IF (SELECT count(*) FROM public.fdw_rows) <> 3 THEN RAISE EXCEPTION 'private backend scan failed'; END IF;
  BEGIN
    PERFORM * FROM backends.test_scan('{"version":1,"policy":{"all":true}}') AS t(id bigint, payload text);
    RAISE EXCEPTION 'caller executed the private backend directly';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
END $$;
\echo ok - table SELECT needs no direct backend EXECUTE privilege
RESET ROLE;

-- ==== Check: a nested loop rescans the foreign table =========================

SET request.jwt.claims = '{"sub":"all"}';
SET enable_material = off;
SET enable_hashjoin = off;
SET enable_mergejoin = off;
SELECT data_proxy.test_ok('a nested loop rescan returns 3 rows on each of 2 passes',
  count(*) = 6)
FROM generate_series(1, 2) AS outer_rows
CROSS JOIN LATERAL (SELECT * FROM public.fdw_rows OFFSET outer_rows * 0) AS inner_rows;
RESET enable_material;
RESET enable_hashjoin;
RESET enable_mergejoin;

-- ==== Check: system columns, parallel mode and row marks =====================
-- The plugin sets no row identity, so a foreign row has ctid (4294967295,0), xmin 0 and the table OID that
-- PostgreSQL fills in. A parallel-unsafe scan runs in the leader with no Gather node, and FOR UPDATE reads the rows
-- again as a copy (ROW_MARK_COPY), because the plugin has no row locks.
SET request.jwt.claims = '{"sub":"all"}';
SELECT data_proxy.test_ok('system columns of a foreign row: ctid is the invalid block, xmin is 0, tableoid is the table',
  count(*) = 3 AND bool_and(ctid = '(4294967295,0)'::tid) AND bool_and(xmin::text = '0') AND bool_and(tableoid = 'public.fdw_rows'::regclass))
FROM public.fdw_rows;

CREATE FUNCTION data_proxy.test_plan_has(query text, node text) RETURNS boolean
LANGUAGE plpgsql AS $$
DECLARE plan jsonb;
BEGIN
  EXECUTE 'EXPLAIN (FORMAT JSON) ' || query INTO plan;
  RETURN jsonb_path_exists(plan, '$.** ? (@."Node Type" == $node)', jsonb_build_object('node', node));
END
$$;
SET debug_parallel_query = on;
SELECT data_proxy.test_ok('debug_parallel_query gives the same rows',
  (SELECT count(*) FROM public.fdw_rows) = 3);
SELECT data_proxy.test_ok('debug_parallel_query keeps the foreign scan out of a Gather node',
  NOT data_proxy.test_plan_has('SELECT count(*) FROM public.fdw_rows', 'Gather'));
RESET debug_parallel_query;

CREATE TABLE public.scan_local(id bigint PRIMARY KEY);
INSERT INTO public.scan_local VALUES (1), (2);
SELECT data_proxy.test_ok('FOR UPDATE on a foreign table returns its rows',
  (SELECT count(*) FROM (SELECT id FROM public.fdw_rows ORDER BY id FOR UPDATE) r) = 3);
SELECT data_proxy.test_ok('FOR UPDATE OF the local table of a join locks only the local rows',
  (SELECT jsonb_agg(l.id ORDER BY l.id) FROM (SELECT l.id FROM public.scan_local l JOIN public.fdw_rows f USING (id) ORDER BY l.id FOR UPDATE OF l) l) = '[1,2]'::jsonb);
SELECT data_proxy.test_ok('FOR UPDATE OF the foreign table of a join returns the joined rows',
  (SELECT jsonb_agg(f.id ORDER BY f.id) FROM (SELECT f.id FROM public.scan_local l JOIN public.fdw_rows f USING (id) ORDER BY f.id FOR UPDATE OF f) f) = '[1,2]'::jsonb);
DROP TABLE public.scan_local;
DROP FUNCTION data_proxy.test_plan_has(text, text);

-- ==== Cleanup ================================================================

DROP FOREIGN TABLE public.fdw_rows;
DROP FUNCTION data_proxy.test_assert_scan();
DROP FUNCTION backends.test_scan(jsonb);
DROP FUNCTION data_proxy.test_ok(text, boolean);
REVOKE USAGE ON SCHEMA data_proxy FROM proxy_test_reader;
DROP ROLE proxy_test_reader;
DROP SERVER pg_data_proxy_test;
DROP EXTENSION pg_data_proxy;
SELECT 'pg_data_proxy scans passed';
