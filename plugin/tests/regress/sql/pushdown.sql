\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages = warning;
CREATE EXTENSION pg_data_proxy;
\getenv regression_input PG_ABS_SRCDIR
\ir :regression_input/fixtures/sdk.sql
CREATE SERVER proxy_pushdown FOREIGN DATA WRAPPER pg_data_proxy;
CREATE ROLE proxy_pushdown_user;
CREATE TABLE public.pushdown_reference(id bigint, flag boolean, payload text);
INSERT INTO public.pushdown_reference VALUES
  (3,NULL,'three'),(1,true,'one'),(NULL,false,'nil'),(1,false,'other'),(2,true,'two');
CREATE FUNCTION backends.pushdown_rows(request jsonb) RETURNS SETOF record
LANGUAGE plpgsql STABLE SET search_path = pg_catalog AS $$
BEGIN
  PERFORM data_proxy.sdk_capture('test.pushdown_request', request);
  PERFORM data_proxy.sdk_plain_request('test.pushdown_request');
  RETURN QUERY SELECT * FROM public.pushdown_reference;
END $$;
REVOKE ALL ON FUNCTION backends.pushdown_rows(jsonb) FROM PUBLIC;
CREATE FOREIGN TABLE public.pushdown_rows(id bigint, flag boolean, payload text)
SERVER proxy_pushdown OPTIONS (backends 'pushdown_rows');
DO $$ BEGIN PERFORM data_proxy.sdk_bind('public.pushdown_rows', 'backends.pushdown_rows(jsonb)'); END $$;
GRANT SELECT ON public.pushdown_rows, public.pushdown_reference TO proxy_pushdown_user;
CREATE FUNCTION public.pushdown_probe(query text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE plan jsonb; actual jsonb; expected jsonb;
BEGIN
  EXECUTE 'EXPLAIN (FORMAT JSON) ' || query INTO plan;
  IF jsonb_path_exists(plan, '$.** ? (@."pg_data_proxy aggregation" != "PostgreSQL-local")')
    OR jsonb_path_exists(plan, '$.** ? (@."pg_data_proxy predicate candidates" != 0)')
    OR jsonb_path_exists(plan, '$.** ? (@."pg_data_proxy ordering keys" != 0)') THEN
    RAISE EXCEPTION 'a backend without capabilities received remote work: %', plan;
  END IF;
  EXECUTE 'SELECT jsonb_agg(to_jsonb(r)) FROM (' || query || ') r' INTO actual;
  EXECUTE 'SELECT jsonb_agg(to_jsonb(r)) FROM (' || replace(query, 'public.pushdown_rows', 'public.pushdown_reference') || ') r' INTO expected;
  IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION 'local rows differ: % / %', actual, expected; END IF;
END $$;
SET ROLE proxy_pushdown_user;
DO $$ BEGIN
  PERFORM public.pushdown_probe('SELECT id FROM public.pushdown_rows WHERE id > 1');
  PERFORM public.pushdown_probe('SELECT id FROM public.pushdown_rows ORDER BY id DESC NULLS LAST');
  PERFORM public.pushdown_probe('SELECT count(*), sum(id) FROM public.pushdown_rows WHERE id > 1');
END $$;
RESET ROLE;
\echo ok - predicates, ordering and aggregates stay local without backend capabilities

CREATE FUNCTION public.removed_switch(command text, expected text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  BEGIN EXECUTE command;
  EXCEPTION WHEN OTHERS THEN IF SQLSTATE = expected THEN RETURN; END IF; RAISE; END;
  RAISE EXCEPTION 'removed switch succeeded: %', command;
END $$;
DO $$ BEGIN
  PERFORM public.removed_switch('SET pg_data_proxy.pushdown = off', '42602');
  PERFORM public.removed_switch('ALTER FOREIGN TABLE public.pushdown_rows OPTIONS (ADD pushdown ''false'')', 'HV00D');
  PERFORM public.removed_switch('ALTER FOREIGN TABLE public.pushdown_rows OPTIONS (ADD ordering ''true'')', 'HV00D');
  PERFORM public.removed_switch('ALTER FOREIGN TABLE public.pushdown_rows OPTIONS (ADD aggregation ''true'')', 'HV00D');
END $$;
\echo ok - the removed global and per-table reader switches fail explicitly

SET plan_cache_mode = force_generic_plan;
PREPARE pushdown_plan(bigint) AS SELECT jsonb_agg(id ORDER BY id) FROM public.pushdown_rows WHERE id > $1;
DO $$ DECLARE actual jsonb; BEGIN
  EXECUTE 'EXECUTE pushdown_plan(1)' INTO actual;
  IF actual <> '[2,3]'::jsonb THEN RAISE EXCEPTION 'generic local result changed: %', actual; END IF;
END $$;
ALTER FOREIGN TABLE public.pushdown_rows OPTIONS (ADD rows '5000');
DO $$ DECLARE plan jsonb; actual jsonb; BEGIN
  EXECUTE 'EXPLAIN (FORMAT JSON) EXECUTE pushdown_plan(1)' INTO plan;
  IF NOT jsonb_path_exists(plan, '$.** ? (@."Node Type" == "Foreign Scan" && @."Plan Rows" == 5000)') THEN
    RAISE EXCEPTION 'ALTER retained a stale public estimate: %', plan;
  END IF;
  EXECUTE 'EXECUTE pushdown_plan(2)' INTO actual;
  IF actual <> '[3]'::jsonb THEN RAISE EXCEPTION 'generic parameter did not rebind'; END IF;
END $$;
\echo ok - ALTER invalidates generic plans and local parameters rebind

CREATE FUNCTION backends.pushdown_alternate(jsonb) RETURNS SETOF record LANGUAGE sql STABLE AS $$
  SELECT 20::bigint, false, 'alternate'::text
$$;
ALTER FOREIGN TABLE public.pushdown_rows OPTIONS (SET backends 'pushdown_alternate');
DO $$ DECLARE actual jsonb; BEGIN
  PERFORM data_proxy.sdk_bind('public.pushdown_rows', 'backends.pushdown_alternate(jsonb)');
  EXECUTE 'EXECUTE pushdown_plan(1)' INTO actual;
  IF actual <> '[20]'::jsonb THEN RAISE EXCEPTION 'generic plan retained the previous backend: %', actual; END IF;
END $$;
DEALLOCATE pushdown_plan;
RESET plan_cache_mode;
ALTER FOREIGN TABLE public.pushdown_rows OPTIONS (SET backends 'pushdown_rows');
DO $$ BEGIN PERFORM data_proxy.sdk_bind('public.pushdown_rows', 'backends.pushdown_rows(jsonb)'); END $$;
\echo ok - a backend option change takes effect on a previously prepared query

SET ROLE proxy_pushdown_user;
SET request.jwt.claims = '{"sub":"denied"}';
DO $$ BEGIN IF (SELECT count(*) FROM public.pushdown_rows) <> 0 THEN RAISE EXCEPTION 'denied subject saw rows'; END IF; END $$;
SET request.jwt.claims = '{"sub":"all"}';
DO $$ BEGIN IF (SELECT count(*) FROM public.pushdown_rows) <> 5 THEN RAISE EXCEPTION 'allowed subject lost rows'; END IF; END $$;
RESET ROLE;
\echo ok - local execution preserves authorization across request subjects
DROP FUNCTION public.pushdown_probe(text), public.removed_switch(text,text);
DROP FOREIGN TABLE public.pushdown_rows;
DROP FUNCTION backends.pushdown_rows(jsonb), backends.pushdown_alternate(jsonb);
DROP TABLE public.pushdown_reference;
DROP ROLE proxy_pushdown_user;
DROP SERVER proxy_pushdown;
DROP EXTENSION pg_data_proxy;
\o
SELECT 'pg_data_proxy capability boundary passed';
