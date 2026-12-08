\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
SET client_min_messages = warning;
CREATE EXTENSION pg_data_proxy;
CREATE SERVER pg_data_proxy_test FOREIGN DATA WRAPPER pg_data_proxy;
CREATE ROLE proxy_test_reader;

-- Return fixture rows according to the current request subject.
CREATE FUNCTION data_proxy.test_scan(request jsonb)
RETURNS TABLE(id bigint, payload text) LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog AS $$
DECLARE
  subject text := current_setting('request.jwt.claims', true)::jsonb ->> 'sub';
BEGIN
  IF (request - 'predicates') <> '{"operation":"scan"}'::jsonb THEN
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
REVOKE ALL ON FUNCTION data_proxy.test_scan(jsonb) FROM public;
GRANT USAGE ON SCHEMA data_proxy TO proxy_test_reader;
GRANT EXECUTE ON FUNCTION data_proxy.test_scan(jsonb) TO proxy_test_reader;
CREATE FOREIGN TABLE public.fdw_rows(id bigint, payload text)
SERVER pg_data_proxy_test OPTIONS (read_function 'data_proxy.test_scan');
GRANT SELECT ON public.fdw_rows TO proxy_test_reader;

-- Check results and planner safety without depending on formatted EXPLAIN text.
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
SET ROLE proxy_test_reader;
SELECT count(*) = 3 AS all_rows FROM public.fdw_rows;
SET request.jwt.claims = '{"sub":"restricted"}';
SELECT count(*) = 1 AND min(id) = 2 AS restricted_rows FROM public.fdw_rows;
SET request.jwt.claims = '{"sub":"denied"}';
SELECT count(*) = 0 AS denied_rows FROM public.fdw_rows;
SET request.jwt.claims = '{"sub":"all"}';
PREPARE changing_subject AS SELECT count(*) FROM public.fdw_rows;
EXECUTE changing_subject;
SET request.jwt.claims = '{"sub":"denied"}';
EXECUTE changing_subject;
DEALLOCATE changing_subject;
RESET ROLE;
REVOKE EXECUTE ON FUNCTION data_proxy.test_scan(jsonb) FROM proxy_test_reader;
SET ROLE proxy_test_reader;
-- Confirm that SPI retains the caller's function execution privilege checks.
DO $$
BEGIN
  BEGIN
    PERFORM * FROM public.fdw_rows;
    RAISE EXCEPTION 'executor privilege check did not run';
  EXCEPTION WHEN insufficient_privilege THEN
    NULL;
  END;
END
$$;
RESET ROLE;
GRANT EXECUTE ON FUNCTION data_proxy.test_scan(jsonb) TO proxy_test_reader;
SET request.jwt.claims = '{"sub":"all"}';
SET enable_material = off;
SET enable_hashjoin = off;
SET enable_mergejoin = off;
SELECT count(*) = 6 AS rescans FROM generate_series(1, 2) AS outer_rows
CROSS JOIN LATERAL (SELECT * FROM public.fdw_rows OFFSET outer_rows * 0) AS inner_rows;
RESET enable_material;
RESET enable_hashjoin;
RESET enable_mergejoin;
DROP FOREIGN TABLE public.fdw_rows;
DROP FUNCTION data_proxy.test_assert_scan();
DROP FUNCTION data_proxy.test_scan(jsonb);
REVOKE USAGE ON SCHEMA data_proxy FROM proxy_test_reader;
DROP ROLE proxy_test_reader;
DROP SERVER pg_data_proxy_test;
DROP EXTENSION pg_data_proxy;
SELECT 'pg_data_proxy scans passed';
