\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on

-- =============================================================================
-- extensions: the DuckDB extensions of the server load offline, with their signatures checked.
--
-- Proves:
--   * ducklake, postgres_scanner, bigquery and datasketches load from the extension directory of
--     pg_duckdb, with auto-install and auto-load off.
--   * httpfs is linked statically.
--
-- Needs:  the server of the image. No application.
-- Output: one `ok - ...` line per check.
-- =============================================================================

\o /dev/null
SET client_min_messages = warning;
SELECT duckdb.raw_query($duck$
  SELECT CASE WHEN install_mode = 'STATICALLY_LINKED' THEN true ELSE error('httpfs must be statically linked') END
  FROM duckdb_extensions() WHERE extension_name = 'httpfs'
$duck$);
\echo ok - httpfs is linked statically
SELECT duckdb.raw_query('LOAD ducklake; LOAD postgres_scanner; LOAD bigquery; LOAD datasketches FROM query.farm');
\echo ok - the baked extensions load without a download
\o
SELECT 'pg_data_proxy duckdb extensions passed';
