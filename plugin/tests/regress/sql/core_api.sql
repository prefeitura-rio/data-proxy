\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
CREATE EXTENSION pg_data_proxy;
\getenv regression_input PG_ABS_SRCDIR
\ir :regression_input/fixtures/sdk.sql
\getenv backend_library PLUGIN_TEST_BACKEND
CREATE FUNCTION data_proxy.test_core(regclass,jsonb,integer DEFAULT 1) RETURNS SETOF record
AS :'backend_library','pg_data_proxy_test_core_api' LANGUAGE c STABLE;
CREATE SERVER core_api_server FOREIGN DATA WRAPPER pg_data_proxy;
CREATE FUNCTION backends.core_api(jsonb) RETURNS SETOF record LANGUAGE sql STABLE AS 'SELECT 1::bigint UNION ALL SELECT 2::bigint UNION ALL SELECT 3::bigint';
CREATE FOREIGN TABLE public.core_api(id bigint) SERVER core_api_server OPTIONS(backends 'core_api');
SELECT data_proxy.sdk_bind('public.core_api','backends.core_api(jsonb)');
DO $$ DECLARE ids bigint[]; BEGIN
  SELECT array_agg(id ORDER BY id) INTO ids FROM data_proxy.test_core('public.core_api',NULL) r(id bigint);
  IF ids IS DISTINCT FROM ARRAY[1::bigint,2::bigint,3::bigint] THEN RAISE EXCEPTION 'core API lost rows'; END IF;
  BEGIN PERFORM * FROM data_proxy.test_core('public.core_api',NULL,2) r(id bigint); RAISE EXCEPTION 'wrong core ABI succeeded';
  EXCEPTION WHEN feature_not_supported THEN NULL; END;
  BEGIN PERFORM * FROM data_proxy.test_core('public.core_api','{"policy":{"all":true}}') r(id bigint); RAISE EXCEPTION 'work replaced authorization';
  EXCEPTION WHEN invalid_parameter_value THEN NULL; END;
  BEGIN PERFORM * FROM data_proxy.test_core('public.core_api','{"limit":"1"}') r(id bigint); RAISE EXCEPTION 'undeclared work succeeded';
  EXCEPTION WHEN feature_not_supported THEN NULL; END;
END $$;
SET request.jwt.claims='{"sub":"denied"}';
DO $$ BEGIN
  IF EXISTS(SELECT FROM data_proxy.test_core('public.core_api',NULL) r(id bigint)) THEN RAISE EXCEPTION 'denied core API returned rows'; END IF;
END $$;
DROP FOREIGN TABLE public.core_api;
DROP FUNCTION backends.core_api(jsonb),data_proxy.test_core(regclass,jsonb,integer);
DROP SERVER core_api_server;
DROP EXTENSION pg_data_proxy;
\o
SELECT 'pg_data_proxy public core services passed';
