\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages=warning;
SELECT plugin_test.publish('attachment_probe');
SELECT plugin_test.authenticate('all');
SELECT count(*) FROM default__plugin.attachment_probe;
UPDATE data_proxy.meta SET settings='{"data_path":"s3://test-bucket/plugin-eval-missing/"}' WHERE table_name='attachment_probe';
\set VERBOSITY sqlstate
\set ON_ERROR_STOP off
SELECT count(*) FROM default__plugin.attachment_probe;
\set observed :SQLSTATE
\set ON_ERROR_STOP on
SELECT :'observed'='XX000' AS mismatched_path \gset
\if :mismatched_path
\else
 DO $$ BEGIN RAISE EXCEPTION 'the cached attachment ignored its changed data path'; END $$;
\endif
\set VERBOSITY default
UPDATE data_proxy.meta SET settings='{"data_path":"s3://test-bucket/plugin/"}' WHERE table_name='attachment_probe';
SELECT count(*) FROM default__plugin.attachment_probe;
CALL duckdb.recycle_ddb();
SELECT count(*) FROM default__plugin.attachment_probe;
DROP FOREIGN TABLE default__plugin.attachment_probe;
DELETE FROM data_proxy.meta WHERE table_name='attachment_probe';
\o
SELECT 'pg_data_proxy attachment parameters passed';
