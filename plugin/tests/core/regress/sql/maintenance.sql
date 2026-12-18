\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages = warning;
\getenv core_fixtures PLUGIN_CORE_FIXTURES
\ir :core_fixtures/differential.sql
ANALYZE cases.rows;
VACUUM cases.rows;
SELECT cases.same('after unsupported maintenance', 'SELECT id FROM :rows');
SELECT cases.error('IMPORT FOREIGN SCHEMA public FROM SERVER cases INTO cases', 'HV00P');
SELECT cases.error('SELECT * FROM cases.rows TABLESAMPLE SYSTEM (100)', '0A000');
DO $$ DECLARE plan jsonb; BEGIN
  EXECUTE 'EXPLAIN (VERBOSE, FORMAT JSON) SELECT id FROM cases.rows WHERE id = 1' INTO plan;
  IF NOT jsonb_path_exists(plan, '$.** ? (@."Node Type" == "Foreign Scan")') THEN RAISE EXCEPTION 'verbose explain lost foreign scan'; END IF;
END $$;
\o
COPY (SELECT id FROM cases.rows ORDER BY id) TO STDOUT;
\echo ok - maintenance leaves scans usable and COPY SELECT streams all native rows
\o /dev/null
DROP SCHEMA cases CASCADE;
DROP FUNCTION backends.cases(jsonb);
DROP SERVER cases;
DROP EXTENSION pg_data_proxy CASCADE;
