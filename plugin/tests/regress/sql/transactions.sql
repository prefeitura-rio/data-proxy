\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages=warning;
SELECT plugin_test.publish('transaction_probe');
SELECT plugin_test.authenticate('all');
DO $$ BEGIN
 BEGIN
  PERFORM id FROM default__plugin.transaction_probe LIMIT 1;
  RAISE EXCEPTION 'cold scan succeeded in an exception block';
 EXCEPTION WHEN feature_not_supported THEN NULL;
 END;
END$$;
SELECT id FROM default__plugin.transaction_probe LIMIT 1;
DO $$ BEGIN
 BEGIN
  PERFORM id FROM default__plugin.transaction_probe LIMIT 1;
  RAISE EXCEPTION 'warm scan succeeded in an exception block';
 EXCEPTION WHEN feature_not_supported THEN NULL;
 END;
END$$;
BEGIN;
DECLARE transaction_probe NO SCROLL CURSOR FOR SELECT * FROM default__plugin.transaction_probe;
SAVEPOINT nested;
\set VERBOSITY sqlstate
\set ON_ERROR_STOP off
FETCH 1 FROM transaction_probe;
\set observed :SQLSTATE
\set ON_ERROR_STOP on
ROLLBACK TO nested;
SELECT :'observed'='0A000' AS guarded \gset
\if :guarded
\else
 DO $$ BEGIN RAISE EXCEPTION 'savepoint scan did not report its unsupported operation'; END $$;
\endif
\set ON_ERROR_STOP off
FETCH 1 FROM transaction_probe;
\set observed :SQLSTATE
\set ON_ERROR_STOP on
ROLLBACK;
SELECT :'observed'='55000' AS failed_cursor \gset
\if :failed_cursor
\else
 DO $$ BEGIN RAISE EXCEPTION 'failed portal resumed after rollback'; END $$;
\endif
\set VERBOSITY default
SELECT count(*) FROM default__plugin.transaction_probe;
DROP FOREIGN TABLE default__plugin.transaction_probe;
DELETE FROM data_proxy.meta WHERE table_name='transaction_probe';
\o
SELECT 'pg_data_proxy transaction limits passed';
