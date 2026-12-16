\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
CREATE EXTENSION pg_data_proxy;
DO $$ BEGIN
  IF EXISTS(SELECT FROM pg_extension WHERE extname='pg_duckdb') THEN
    RAISE EXCEPTION 'core boundary requires PostgreSQL without pg_duckdb';
  END IF;
END $$;
\getenv regression_input PG_ABS_SRCDIR
\ir :regression_input/fixtures/sdk.sql
CREATE SERVER core_boundary FOREIGN DATA WRAPPER pg_data_proxy;
CREATE FUNCTION backends.core_boundary(jsonb) RETURNS SETOF record LANGUAGE sql STABLE AS 'SELECT 42::bigint';
CREATE FOREIGN TABLE public.core_boundary(id bigint) SERVER core_boundary OPTIONS(backends 'core_boundary');
SELECT data_proxy.sdk_bind('public.core_boundary','backends.core_boundary(jsonb)');
DO $$ BEGIN
  IF (SELECT id FROM public.core_boundary) IS DISTINCT FROM 42::bigint THEN
    RAISE EXCEPTION 'core SQL dispatch depends on DuckDB';
  END IF;
END $$;
DROP FOREIGN TABLE public.core_boundary;
DROP FUNCTION backends.core_boundary(jsonb);
\getenv backend_library PLUGIN_TEST_BACKEND
CREATE SCHEMA plugin_test;
CREATE FUNCTION plugin_test.library_reference(jsonb) RETURNS TABLE(id bigint,label text)
LANGUAGE sql STABLE AS 'SELECT 7::bigint,''library''::text';
CREATE FUNCTION backends.core_library(jsonb) RETURNS SETOF record
AS :'backend_library','pg_data_proxy_test_handler' LANGUAGE c STABLE;
CREATE FOREIGN TABLE public.core_library(id bigint,label text) SERVER core_boundary OPTIONS(backends 'core_library');
SELECT data_proxy.sdk_bind('public.core_library','backends.core_library(jsonb)');
DO $$ BEGIN
  IF (SELECT label FROM public.core_library WHERE id=7) IS DISTINCT FROM 'library' THEN
    RAISE EXCEPTION 'core library dispatch depends on DuckDB';
  END IF;
END $$;
DROP FOREIGN TABLE public.core_library;
DROP FUNCTION backends.core_library(jsonb),plugin_test.library_reference(jsonb);
DROP SCHEMA plugin_test;
DROP SERVER core_boundary;
DROP EXTENSION pg_data_proxy;
\o
SELECT 'pg_data_proxy core works without DuckDB';
