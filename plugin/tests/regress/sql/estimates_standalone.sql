\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages=warning;
CREATE EXTENSION pg_data_proxy;
CREATE SERVER proxy_estimate_test FOREIGN DATA WRAPPER pg_data_proxy;
CREATE TABLE public.estimate_reference(id bigint);
INSERT INTO public.estimate_reference SELECT generate_series(1,7);

-- Execute the fixture only for row-count checks, never during planning.
CREATE FUNCTION data_proxy.estimate_reader(jsonb) RETURNS TABLE(id bigint)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=pg_catalog AS $$
BEGIN
  IF current_setting('test.estimate_planning',true)='on' THEN RAISE EXCEPTION 'reader executed during planning'; END IF;
  RETURN QUERY SELECT r.id FROM public.estimate_reference r
    WHERE current_setting('app.claim_sub',true)='all'
      OR (current_setting('app.claim_sub',true)='restricted' AND r.id=1);
END
$$;
CREATE FOREIGN TABLE public.estimate_rows(id bigint) SERVER proxy_estimate_test
OPTIONS(read_function 'data_proxy.estimate_reader');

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
INSERT INTO public.estimate_reference VALUES(8);
DO $$ DECLARE plan jsonb; BEGIN
  EXECUTE 'EXPLAIN (FORMAT JSON) EXECUTE estimate_generic(1)' INTO plan;
  IF (plan->0->'Plan'->>'Plan Rows')::numeric<>1000 THEN RAISE EXCEPTION 'publication affected estimate'; END IF;
END $$;
ALTER FOREIGN TABLE public.estimate_rows OPTIONS(ADD rows '5000');
DO $$ DECLARE plan jsonb; BEGIN
  EXECUTE 'EXPLAIN (FORMAT JSON) EXECUTE estimate_generic(1)' INTO plan;
  IF (plan->0->'Plan'->>'Plan Rows')::numeric<>5000 THEN RAISE EXCEPTION 'public estimate option ignored'; END IF;
END $$;
DEALLOCATE estimate_generic;
RESET plan_cache_mode;
DROP FOREIGN TABLE public.estimate_rows;
DROP FUNCTION data_proxy.estimate_reader(jsonb);
DROP TABLE public.estimate_reference;
DROP SERVER proxy_estimate_test;
DROP EXTENSION pg_data_proxy;
\o
SELECT 'pg_data_proxy standalone estimates passed';
