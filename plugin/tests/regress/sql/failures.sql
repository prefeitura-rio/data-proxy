\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on

-- =============================================================================
-- failures: a scan that fails in DuckDB leaves the backend usable.
--
-- Proves:
--   * A foreign table whose DuckLake source table does not exist fails the scan.
--   * A foreign table whose DuckLake source table lacks the columns of the foreign table fails the scan.
--   * After each failure, the next scan of a healthy table in the same session returns every row.
--   * Three alternating rounds of both failures leave the backend and the session usable.
--
-- Needs:  the application fixture, DuckLake and S3. It copies the seven fixture rows into its own tables.
-- Output: `expect SQLSTATE` marks the errors that the test provokes on purpose. Each `ok - ...` line is one check.
-- =============================================================================

\o /dev/null
SET client_min_messages = warning;
SELECT duckdb.raw_query('LOAD httpfs; LOAD postgres_scanner; LOAD ducklake');
SELECT duckdb.raw_query($q$ATTACH 'ducklake:ducklake_catalog' AS failure_writer
(DATA_PATH 's3://test-bucket/plugin/', METADATA_SCHEMA 'default__plugin')$q$);
SELECT duckdb.raw_query($q$CREATE TABLE failure_writer.failure_rows AS SELECT * FROM failure_writer.rows
WHERE name IN ('alpha','beta','charlie','delta','null-id','minimum','maximum')$q$);
CREATE TABLE plugin_test.failure_reference AS SELECT * FROM plugin_test.reference
WHERE name IN ('alpha','beta','charlie','delta','null-id','minimum','maximum');
GRANT SELECT ON plugin_test.failure_reference TO "user";
SELECT plugin_test.publish('failure_ok', '[{"backend":"duckdb","source":"ducklake","coverage":"synced","reference":"failure_rows"}]');
SELECT plugin_test.publish('failure_missing', '[{"backend":"duckdb","source":"ducklake","coverage":"synced","reference":"no_such_table"}]');
SELECT duckdb.raw_query($q$CREATE TABLE failure_writer.failure_narrow AS SELECT id FROM failure_writer.rows$q$);
SELECT plugin_test.publish('failure_narrow', '[{"backend":"duckdb","source":"ducklake","coverage":"synced","reference":"failure_narrow"}]');
SELECT plugin_test.authenticate('all');
SET ROLE dp_api;
\o
\set VERBOSITY sqlstate
\echo expect SQLSTATE for a missing source table and a source table without the columns, three times each:
\set ON_ERROR_STOP off
SELECT count(*) FROM default__plugin.failure_missing;
\set ON_ERROR_STOP on
SELECT count(*) = (SELECT count(*) FROM plugin_test.failure_reference) AS healthy FROM default__plugin.failure_ok \gset
\if :healthy
\else
  \echo not ok - a healthy scan failed after a missing failure
  \quit
\endif
\set ON_ERROR_STOP off
SELECT name FROM default__plugin.failure_narrow;
\set ON_ERROR_STOP on
SELECT count(*) = (SELECT count(*) FROM plugin_test.failure_reference) AS healthy FROM default__plugin.failure_ok \gset
\if :healthy
\else
  \echo not ok - a healthy scan failed after a narrow failure
  \quit
\endif
\set ON_ERROR_STOP off
SELECT count(*) FROM default__plugin.failure_missing;
\set ON_ERROR_STOP on
SELECT count(*) = (SELECT count(*) FROM plugin_test.failure_reference) AS healthy FROM default__plugin.failure_ok \gset
\if :healthy
\else
  \echo not ok - a healthy scan failed after a missing failure
  \quit
\endif
\set ON_ERROR_STOP off
SELECT name FROM default__plugin.failure_narrow;
\set ON_ERROR_STOP on
SELECT count(*) = (SELECT count(*) FROM plugin_test.failure_reference) AS healthy FROM default__plugin.failure_ok \gset
\if :healthy
\else
  \echo not ok - a healthy scan failed after a narrow failure
  \quit
\endif
\set ON_ERROR_STOP off
SELECT count(*) FROM default__plugin.failure_missing;
\set ON_ERROR_STOP on
SELECT count(*) = (SELECT count(*) FROM plugin_test.failure_reference) AS healthy FROM default__plugin.failure_ok \gset
\if :healthy
\else
  \echo not ok - a healthy scan failed after a missing failure
  \quit
\endif
\set ON_ERROR_STOP off
SELECT name FROM default__plugin.failure_narrow;
\set ON_ERROR_STOP on
SELECT count(*) = (SELECT count(*) FROM plugin_test.failure_reference) AS healthy FROM default__plugin.failure_ok \gset
\if :healthy
\else
  \echo not ok - a healthy scan failed after a narrow failure
  \quit
\endif
\set VERBOSITY default
\echo ok - a healthy scan returns every row after each failed scan
\o /dev/null
RESET ROLE;
\o
CREATE FUNCTION pg_temp.failure_scan(text,jsonb) RETURNS SETOF record
AS '$libdir/pg_data_proxy','pg_data_proxy_backend_scan_rows' LANGUAGE c STABLE;
INSERT INTO backends.duckdb__sources(name,type,load,scan_function)
VALUES ('failure_loader','bigquery','THIS IS NOT SQL','bigquery_scan');
INSERT INTO data_proxy.backends(name,handler,protocol,enabled,capabilities,options)
SELECT 'failure_disabled',handler,protocol,false,capabilities,options FROM data_proxy.backends WHERE name='duckdb';
\set ON_ERROR_STOP off
SELECT * FROM pg_temp.failure_scan('duckdb','{
 "version":1,"table":{"schema":"default__plugin","name":"rows"},
 "policy":{"all":true},"columns":[{"name":"id","type":"BIGINT"}],
 "sources":[{"name":"ducklake","reference":"rows","include":[{"type":"all"}],"exclude":[]}]}'
) t(id bigint);
\set observed :SQLSTATE
\set message :LAST_ERROR_MESSAGE
\set ON_ERROR_STOP on
SELECT :'observed'='55000' AND :'message'='DuckLake table has no published data_path' AS path_error \gset
\if :path_error
\else
 DO $$ BEGIN RAISE EXCEPTION 'missing path error changed'; END $$;
\endif
\set ON_ERROR_STOP off
SELECT * FROM pg_temp.failure_scan('duckdb','{
 "version":1,"table":{"schema":"default__plugin","name":"rows"},
 "policy":{"all":true},"columns":[{"name":"id","type":"BIGINT"}],
 "sources":[{"name":"failure_loader","reference":"project.dataset.rows","include":[{"type":"all"}],"exclude":[]}]}'
) t(id bigint);
\set observed :SQLSTATE
\set ON_ERROR_STOP on
SELECT :'observed'='XX000' AS loader_error \gset
\if :loader_error
\else
 DO $$ BEGIN RAISE EXCEPTION 'loader error changed'; END $$;
\endif
\set ON_ERROR_STOP off
SELECT * FROM pg_temp.failure_scan('failure_disabled','{"version":1,"policy":{"all":true}}') t(id bigint);
\set observed :SQLSTATE
\set message :LAST_ERROR_MESSAGE
\set ON_ERROR_STOP on
SELECT :'observed'='55000' AND :'message'='backend failure_disabled is unavailable' AS disabled_error \gset
\if :disabled_error
\else
 DO $$ BEGIN RAISE EXCEPTION 'disabled backend error changed'; END $$;
\endif
DELETE FROM backends.duckdb__sources WHERE name='failure_loader';
DELETE FROM data_proxy.backends WHERE name='failure_disabled';
SELECT 'pg_data_proxy failures passed';
