\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages = warning;
CREATE EXTENSION pg_data_proxy;
\getenv regression_input PG_ABS_SRCDIR
\ir :regression_input/fixtures/sdk.sql
CREATE SERVER pg_data_proxy_test FOREIGN DATA WRAPPER pg_data_proxy;
CREATE FUNCTION data_proxy.test_error(command text, expected_state text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  BEGIN
    EXECUTE command;
  EXCEPTION WHEN OTHERS THEN
    IF SQLSTATE = expected_state THEN RETURN; END IF;
    RAISE;
  END;
  RAISE EXCEPTION 'command did not fail: %', command;
END $$;
CREATE FUNCTION backends.options_test(jsonb) RETURNS SETOF record LANGUAGE sql STABLE AS 'SELECT 1::bigint';

SELECT data_proxy.test_error('CREATE SERVER bad FOREIGN DATA WRAPPER pg_data_proxy OPTIONS (rows ''12'')', 'HV00D');
SELECT data_proxy.test_error('CREATE FOREIGN TABLE bad(id bigint) SERVER pg_data_proxy_test', '22023');
SELECT data_proxy.test_error('CREATE FOREIGN TABLE bad(id bigint) SERVER pg_data_proxy_test OPTIONS (unknown ''x'')', 'HV00D');
DO $$ DECLARE name text; value text; BEGIN
  FOREACH name IN ARRAY ARRAY['read_function','aggregate_function','ordering','aggregation','pushdown'] LOOP
    PERFORM data_proxy.test_error(format('CREATE FOREIGN TABLE bad(id bigint) SERVER pg_data_proxy_test OPTIONS (backends ''options_test'', %I ''x'')', name), 'HV00D');
  END LOOP;
  FOREACH value IN ARRAY ARRAY['', ',options_test', 'options_test,', 'options_test,,duckdb', 'options_test:other', 'duckdb:', 'duckdb::ducklake', 'bad;SELECT 1'] LOOP
    PERFORM data_proxy.test_error(format('CREATE FOREIGN TABLE bad(id bigint) SERVER pg_data_proxy_test OPTIONS (backends %L)', value), '22023');
  END LOOP;
END $$;
\echo ok - backends is required and removed reader options and malformed lists fail
CREATE FOREIGN TABLE source_types(id bigint OPTIONS (source_type 'BIGINT')) SERVER pg_data_proxy_test OPTIONS (backends 'duckdb:ducklake,crm');
SELECT data_proxy.test_error('ALTER FOREIGN TABLE source_types ALTER COLUMN id OPTIONS (SET source_type '''')', '22023');
SELECT data_proxy.test_error('ALTER FOREIGN TABLE source_types OPTIONS (ADD source_type ''BIGINT'')', 'HV00D');
SELECT data_proxy.test_error('CREATE SERVER bad FOREIGN DATA WRAPPER pg_data_proxy OPTIONS (source_type ''BIGINT'')', 'HV00D');
DROP FOREIGN TABLE source_types;
\echo ok - source_type belongs only to columns and rejects an empty value

-- ==== Check: the unique_key option ============================================
SELECT data_proxy.test_error(
  'CREATE FOREIGN TABLE empty_key(id bigint) SERVER pg_data_proxy_test OPTIONS (backends ''options_test'', unique_key '''')', '22023');
SELECT data_proxy.test_error(
  'CREATE SERVER bad_key FOREIGN DATA WRAPPER pg_data_proxy OPTIONS (unique_key ''id'')', 'HV00D');
CREATE FOREIGN TABLE keyed(id bigint) SERVER pg_data_proxy_test OPTIONS (backends 'options_test', unique_key 'id');
SELECT data_proxy.test_error('ALTER FOREIGN TABLE keyed OPTIONS (ADD unique_key ''id'')', '42710');
ALTER FOREIGN TABLE keyed OPTIONS (SET unique_key 'missing');
SELECT data_proxy.test_error('SELECT id FROM keyed', '22023');
ALTER FOREIGN TABLE keyed OPTIONS (DROP unique_key);
DROP FOREIGN TABLE keyed;
\echo ok - unique_key rejects an empty value, server scope and a repeat, and a column that the table lacks raises 22023 at plan time

-- ==== Check: the rows estimate ================================================

CREATE FOREIGN TABLE valid_options(id bigint) SERVER pg_data_proxy_test
OPTIONS (backends 'options_test', rows '25');
DO $$ BEGIN PERFORM data_proxy.sdk_bind('valid_options', 'backends.options_test(jsonb)'); END $$;
SELECT data_proxy.test_error('ALTER FOREIGN TABLE valid_options OPTIONS (DROP backends)', '22023');
\echo ok - dropping backends is rejected

-- ALTER keeps the validation: no non-finite, negative, padded or partial number.
DO $$
DECLARE value text;
BEGIN
  FOREACH value IN ARRAY ARRAY['NaN','Infinity','-Infinity','-1','',' 12','12 ',E'12\t','1e9999','-1e9999','1e-9999','12rows','rows','1,5','+Infinity','nan'] LOOP
    PERFORM data_proxy.test_error(format('ALTER FOREIGN TABLE valid_options OPTIONS (SET rows %L)',value),'22023');
  END LOOP;
END
$$;
\echo ok - ALTER rejects 16 invalid rows values (NaN, Infinity, negative, padded, partial, overflow)

-- Accepted estimates take effect in the planner and keep their value. PostgreSQL rounds the estimate and clamps it to one row.
DO $$
DECLARE
  item record;
  plan jsonb;
BEGIN
  FOR item IN SELECT * FROM (VALUES ('0', 1), ('1000', 1000), ('2.5', 2), ('3.5', 4), ('1e6', 1000000), ('0.4', 1), ('1E3', 1000), ('0x10', 16), ('+5', 5)) AS v(input, expected) LOOP
    EXECUTE format('ALTER FOREIGN TABLE valid_options OPTIONS (SET rows %L)', item.input);
    EXECUTE 'EXPLAIN (FORMAT JSON) SELECT * FROM valid_options' INTO plan;
    IF (plan -> 0 -> 'Plan' ->> 'Plan Rows')::bigint IS DISTINCT FROM item.expected THEN
      RAISE EXCEPTION 'estimate % planned % rows, expected %', item.input, plan -> 0 -> 'Plan' ->> 'Plan Rows', item.expected;
    END IF;
  END LOOP;
  -- A rejected value leaves the previous estimate in place.
  PERFORM data_proxy.test_error('ALTER FOREIGN TABLE valid_options OPTIONS (SET rows ''12rows'')','22023');
  EXECUTE 'EXPLAIN (FORMAT JSON) SELECT * FROM valid_options' INTO plan;
  IF (plan -> 0 -> 'Plan' ->> 'Plan Rows')::bigint <> 5 THEN
    RAISE EXCEPTION 'a rejected estimate changed the stored value: %', plan;
  END IF;
END
$$;
\echo ok - 9 accepted rows values reach the planner, rounded and clamped to one row
\echo ok - a rejected rows value keeps the previous estimate
SELECT data_proxy.test_error('ALTER FOREIGN TABLE valid_options OPTIONS (ADD rows ''1'')','42710');
\echo ok - adding rows twice is rejected (42710 = duplicate object)
ALTER FOREIGN TABLE valid_options OPTIONS (SET rows '1e3');
ALTER FOREIGN TABLE valid_options OPTIONS (SET rows '25');
-- ==== Check: the table is read-only ===========================================
-- 0A000 = feature not supported.
SELECT data_proxy.test_error('INSERT INTO valid_options VALUES (2)', '0A000');
SELECT data_proxy.test_error('UPDATE valid_options SET id=2', '0A000');
SELECT data_proxy.test_error('DELETE FROM valid_options', '0A000');
\echo ok - INSERT, UPDATE and DELETE are rejected
SELECT data_proxy.test_error('TRUNCATE valid_options', '0A000');
\echo ok - TRUNCATE is rejected

DO $$ DECLARE name text; hint text; state text; item record; BEGIN
  FOREACH name IN ARRAY ARRAY['rows','backends','unique_key'] LOOP
    PERFORM data_proxy.test_error(format('CREATE FOREIGN TABLE repeated(id bigint) SERVER pg_data_proxy_test OPTIONS (backends ''options_test'', %I ''1'', %I ''2'')', name, name), '42710');
  END LOOP;
  FOR item IN SELECT * FROM (VALUES ('rowz', 'rows'), ('backens', 'backends'), ('unique_kay', 'unique_key')) v(typo, expected) LOOP
    BEGIN
      EXECUTE format('CREATE FOREIGN TABLE typo(id bigint) SERVER pg_data_proxy_test OPTIONS (backends ''options_test'', %I ''1'')', item.typo);
      RAISE EXCEPTION 'option accepted';
    EXCEPTION WHEN OTHERS THEN
      GET STACKED DIAGNOSTICS hint = PG_EXCEPTION_HINT;
      state := SQLSTATE;
    END;
    IF state <> 'HV00D' OR hint IS DISTINCT FROM format('Perhaps you meant the option "%s".', item.expected) THEN
      RAISE EXCEPTION 'unexpected option hint: % / %', state, hint;
    END IF;
  END LOOP;
  BEGIN
    CREATE FOREIGN TABLE far_typo(id bigint) SERVER pg_data_proxy_test OPTIONS (backends 'options_test', zzzzzzzz '1');
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS hint = PG_EXCEPTION_HINT;
    state := SQLSTATE;
  END;
  IF state <> 'HV00D' OR hint IS DISTINCT FROM '' THEN RAISE EXCEPTION 'unrelated option got a hint'; END IF;
END $$;
\echo ok - repeated options fail and unknown options keep precise hints
DROP FOREIGN TABLE valid_options;
DROP SERVER pg_data_proxy_test;
DROP FUNCTION backends.options_test(jsonb), data_proxy.test_error(text, text);
DROP EXTENSION pg_data_proxy;
\o
SELECT 'pg_data_proxy options passed';
