\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages = warning;
\getenv core_fixtures PLUGIN_CORE_FIXTURES
\ir :core_fixtures/differential.sql
BEGIN READ ONLY;
SELECT cases.same('read-only transaction', 'SELECT id, value FROM :rows WHERE id > 1');
COMMIT;
BEGIN;
SAVEPOINT before_scan;
SELECT cases.same('before savepoint rollback', 'SELECT id FROM :rows');
SELECT cases.error('SELECT 1 / 0 FROM cases.rows', '22012');
ROLLBACK TO before_scan;
SELECT cases.same('after savepoint rollback', 'SELECT id FROM :rows');
RELEASE SAVEPOINT before_scan;
COMMIT;
BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY;
SELECT cases.same('repeatable read', 'SELECT * FROM :rows');
COMMIT;
BEGIN ISOLATION LEVEL SERIALIZABLE READ ONLY;
SELECT cases.same('serializable read-only', 'SELECT * FROM :rows');
COMMIT;
SET default_transaction_read_only = on;
SELECT cases.same('session read-only', 'SELECT id FROM :rows');
RESET default_transaction_read_only;
\o
\echo ok - read-only, repeatable-read, serializable and savepoint scans retain native results
\o /dev/null
DROP SCHEMA cases CASCADE;
DROP FUNCTION backends.cases(jsonb);
DROP SERVER cases;
DROP EXTENSION pg_data_proxy CASCADE;
