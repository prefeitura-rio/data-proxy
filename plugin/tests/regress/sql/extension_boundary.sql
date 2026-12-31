\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages=warning;
BEGIN;
CREATE FUNCTION backends.invalid_routine(jsonb) RETURNS SETOF record
AS '$libdir/pg_data_proxy_duckdb','pg_data_proxy_duckdb_handler' LANGUAGE c STABLE;
DO $$ BEGIN
 BEGIN
  PERFORM backends.register('invalid_routine','backends.invalid_routine(jsonb)','{}');
  RAISE EXCEPTION 'a C handler with the SQL signature succeeded';
 EXCEPTION WHEN invalid_parameter_value THEN NULL;
 END;
END $$;
DROP FUNCTION backends.invalid_routine(jsonb);
-- Isolate extension lifecycle from application fixture tables. ROLLBACK restores them all.
DO $$ DECLARE item record; BEGIN
  FOR item IN SELECT c.oid::regclass AS relation FROM pg_class c
    JOIN pg_foreign_table t ON t.ftrelid=c.oid
    JOIN pg_foreign_server s ON s.oid=t.ftserver
    JOIN pg_foreign_data_wrapper w ON w.oid=s.srvfdw
    WHERE w.fdwname='pg_data_proxy'
  LOOP EXECUTE format('DROP FOREIGN TABLE %s',item.relation); END LOOP;
END $$;
DROP EXTENSION pg_data_proxy_duckdb;
DO $$ BEGIN
  IF EXISTS(SELECT FROM data_proxy.backends WHERE name='duckdb') THEN
    RAISE EXCEPTION 'backend registration survived DROP EXTENSION';
  END IF;
  IF to_regclass('backends.duckdb__sources') IS NOT NULL
    OR to_regprocedure('backends.duckdb__policy_filter(jsonb)') IS NOT NULL
    OR to_regprocedure('backends.duckdb__attach_schema(text)') IS NOT NULL
    OR to_regprocedure('api.files(text,text)') IS NOT NULL
    OR to_regprocedure('backends.duckdb__configure_ducklake(text,text,text,boolean,integer,text)') IS NOT NULL
    OR to_regprocedure('backends.duckdb__provision_connections(jsonb)') IS NOT NULL
    OR to_regprocedure('api.current_snapshot()') IS NOT NULL
    OR to_regprocedure('api.changes(text,bigint,bigint)') IS NOT NULL
    OR to_regprocedure('api.approx_count_distinct(text,text,text,text[],integer,jsonb)') IS NOT NULL
    OR to_regprocedure('api.approx_count_distinct(anyelement,integer)') IS NOT NULL
    OR to_regprocedure('backends.duckdb__approximate_state(bigint,anyelement,integer)') IS NOT NULL
    OR to_regprocedure('backends.duckdb__attach_ducklake(text,text)') IS NOT NULL
    OR to_regprocedure('backends.duckdb__setup()') IS NOT NULL THEN
    RAISE EXCEPTION 'DuckDB objects survived extension removal';
  END IF;
  IF to_regnamespace('backends') IS NULL
    OR NOT EXISTS(SELECT FROM pg_extension WHERE extname='pg_data_proxy') THEN
    RAISE EXCEPTION 'removing DuckDB removed the core';
  END IF;
END $$;
CREATE EXTENSION pg_data_proxy_duckdb;
DO $$ BEGIN
  IF (SELECT count(*) FROM data_proxy.backends WHERE name='duckdb' AND handler IS NOT NULL) <> 1
    OR to_regclass('backends.duckdb__sources') IS NULL THEN
    RAISE EXCEPTION 'CREATE EXTENSION did not register its backend and sources';
  END IF;
END $$;
CREATE SERVER extension_boundary FOREIGN DATA WRAPPER pg_data_proxy;
CREATE FOREIGN TABLE public.extension_boundary(id bigint) SERVER extension_boundary OPTIONS(backends 'duckdb:ducklake');
DO $$ BEGIN
  BEGIN PERFORM backends.unregister('duckdb'); RAISE EXCEPTION 'a referenced backend was unregistered';
  EXCEPTION WHEN dependent_objects_still_exist THEN NULL; END;
  BEGIN EXECUTE 'DROP EXTENSION pg_data_proxy_duckdb'; RAISE EXCEPTION 'a referenced extension was removed';
  EXCEPTION WHEN dependent_objects_still_exist THEN NULL; END;
END $$;
ROLLBACK;
\o
SELECT 'pg_data_proxy DuckDB extension lifecycle passed';
