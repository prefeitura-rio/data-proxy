\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on

-- =============================================================================
-- estimates_standalone: the row estimate never depends on the subject or on data.
--
-- Proves:
--   * EXPLAIN plans 1000 rows and the same plan for the subjects all, restricted and denied.
--     The reader never runs during planning.
--   * A generic prepared plan stays the same across subjects.
--   * Publishing a new row does not change the estimate.
--   * The `rows` option changes the estimate to 5000.
--
-- Needs:  only the extension. No application, no DuckDB.
-- Output: each `ok - ...` line in expected/estimates_standalone.out is one passed check.
-- =============================================================================

-- Silence query output. \echo labels still print, because \echo ignores \o.
\o /dev/null
SET client_min_messages=warning;

-- ==== Fixture =================================================================
CREATE EXTENSION pg_data_proxy;
\getenv regression_input PG_ABS_SRCDIR
\ir :regression_input/fixtures/sdk.sql
CREATE SERVER proxy_estimate_test FOREIGN DATA WRAPPER pg_data_proxy;
CREATE TABLE public.estimate_reference(id bigint);
INSERT INTO public.estimate_reference SELECT generate_series(1,7);

-- Reader: returns rows by subject, and fails when test.estimate_planning is on.
CREATE FUNCTION backends.estimate_reader(jsonb) RETURNS SETOF record
LANGUAGE plpgsql STABLE SET search_path=pg_catalog AS $$
BEGIN
  IF current_setting('test.estimate_planning',true)='on' THEN RAISE EXCEPTION 'reader executed during planning'; END IF;
  RETURN QUERY SELECT r.id FROM public.estimate_reference r
    WHERE current_setting('app.claim_sub',true)='all'
      OR (current_setting('app.claim_sub',true)='restricted' AND r.id=1);
END
$$;
CREATE FOREIGN TABLE public.estimate_rows(id bigint) SERVER proxy_estimate_test
OPTIONS (backends 'estimate_reader');
DO $$ BEGIN PERFORM data_proxy.sdk_bind('public.estimate_rows', 'backends.estimate_reader(jsonb)'); END $$;


-- ==== Check: the plan ignores the subject =====================================
-- All ordinary EXPLAIN fields must remain independent of the current subject.
DO $$
DECLARE subject text; actual bigint; plan jsonb; baseline jsonb;
BEGIN
  FOREACH subject IN ARRAY ARRAY['all','restricted','denied'] LOOP
    PERFORM set_config('app.claim_sub',subject,false);
    SELECT count(*) INTO actual FROM public.estimate_rows;
    IF actual<>(CASE subject WHEN 'all' THEN 7 WHEN 'restricted' THEN 1 ELSE 0 END) THEN RAISE EXCEPTION 'wrong subject fixture'; END IF;
  END LOOP;
  PERFORM set_config('test.estimate_planning','on',false);
  FOREACH subject IN ARRAY ARRAY['all','restricted','denied'] LOOP
    PERFORM set_config('app.claim_sub',subject,false);
    EXECUTE 'EXPLAIN (FORMAT JSON) SELECT * FROM public.estimate_rows WHERE id>1' INTO plan;
    IF (plan->0->'Plan'->>'Plan Rows')::numeric<>1000 THEN RAISE EXCEPTION 'wrong public default'; END IF;
    IF baseline IS NULL THEN baseline:=plan; ELSIF plan IS DISTINCT FROM baseline THEN RAISE EXCEPTION 'plan changed with subject'; END IF;
  END LOOP;
END
$$;
\echo ok - the reader returns 7, 1 and 0 rows for the subjects all, restricted and denied
\echo ok - EXPLAIN plans 1000 rows, identical for all 3 subjects, without running the reader

-- ==== Check: generic plan, publication and the rows option ====================
SET plan_cache_mode=force_generic_plan;
PREPARE estimate_generic(bigint) AS SELECT * FROM public.estimate_rows WHERE id>$1;
DO $$
DECLARE baseline jsonb; plan jsonb; subject text;
BEGIN
  FOREACH subject IN ARRAY ARRAY['all','restricted','denied'] LOOP
    PERFORM set_config('app.claim_sub',subject,false);
    EXECUTE 'EXPLAIN (FORMAT JSON) EXECUTE estimate_generic(1)' INTO plan;
    IF baseline IS NULL THEN baseline:=plan; ELSIF plan IS DISTINCT FROM baseline THEN RAISE EXCEPTION 'generic plan changed with subject'; END IF;
  END LOOP;
END
$$;
\echo ok - a generic plan is identical for all 3 subjects
INSERT INTO public.estimate_reference VALUES(8);
DO $$ DECLARE plan jsonb; BEGIN
  EXECUTE 'EXPLAIN (FORMAT JSON) EXECUTE estimate_generic(1)' INTO plan;
  IF (plan->0->'Plan'->>'Plan Rows')::numeric<>1000 THEN RAISE EXCEPTION 'publication affected estimate'; END IF;
END $$;
\echo ok - a new row does not change the estimate
ALTER FOREIGN TABLE public.estimate_rows OPTIONS(ADD rows '5000');
DO $$ DECLARE plan jsonb; BEGIN
  EXECUTE 'EXPLAIN (FORMAT JSON) EXECUTE estimate_generic(1)' INTO plan;
  IF (plan->0->'Plan'->>'Plan Rows')::numeric<>5000 THEN RAISE EXCEPTION 'public estimate option ignored'; END IF;
END $$;
\echo ok - the rows option changes the estimate to 5000, also in a cached generic plan
DEALLOCATE estimate_generic;
RESET plan_cache_mode;

-- ==== Cleanup =================================================================
DROP FOREIGN TABLE public.estimate_rows;
DROP FUNCTION backends.estimate_reader(jsonb);
DROP TABLE public.estimate_reference;
DROP SERVER proxy_estimate_test;
DROP EXTENSION pg_data_proxy;
\o
SELECT 'pg_data_proxy standalone estimates passed';
