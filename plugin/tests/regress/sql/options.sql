\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on

-- =============================================================================
-- options: CREATE and ALTER validation of foreign data wrapper options.
--
-- Proves:
--   * An invalid option, a missing option and an unknown option fail with the right SQLSTATE.
--   * The reader function must sit in data_proxy, use SECURITY DEFINER, be STABLE,
--     have an owner that the extension trusts, and return a fixed row type.
--   * `ordering` and `aggregation` accept only booleans, and `aggregation` needs `aggregate_function`.
--   * `rows` accepts only finite non-negative numbers. ALTER keeps the same rules.
--   * An accepted `rows` value reaches the planner. A rejected value keeps the old one.
--   * INSERT, UPDATE and DELETE fail because the foreign table is read-only.
--
-- Needs:  only the extension. No application, no DuckDB.
-- Output: each `ok - ...` line in expected/options.out is one passed group of checks.
-- =============================================================================

\o /dev/null
SET client_min_messages = warning;

-- ==== Fixture =================================================================
CREATE EXTENSION pg_data_proxy;
CREATE SERVER pg_data_proxy_test FOREIGN DATA WRAPPER pg_data_proxy;

-- Helper: run a command and require that it fails with the given SQLSTATE.
CREATE FUNCTION data_proxy.test_error(command text, expected_state text)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  BEGIN
    EXECUTE command;
  EXCEPTION WHEN OTHERS THEN
    IF SQLSTATE = expected_state THEN
      RETURN;
    END IF;
    RAISE;
  END;
  RAISE EXCEPTION 'command did not fail: %', command;
END
$$;

-- Supply a trusted executor with the required signature.
CREATE FUNCTION data_proxy.test_rows(jsonb)
RETURNS TABLE(id bigint) LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog AS 'SELECT 1::bigint';
-- Demonstrate that executors outside the private schema are invalid.
CREATE FUNCTION public.test_rows(jsonb)
RETURNS TABLE(id bigint) LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog AS 'SELECT 1::bigint';
-- Demonstrate that an invoker-security executor is invalid.
CREATE FUNCTION data_proxy.test_invoker(jsonb)
RETURNS TABLE(id bigint) LANGUAGE sql STABLE
SET search_path = pg_catalog AS 'SELECT 1::bigint';

CREATE ROLE proxy_untrusted_owner;
-- Demonstrate that an unrelated owner cannot supply the trusted executor.
CREATE FUNCTION data_proxy.test_owner(jsonb)
RETURNS TABLE(id bigint) LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog AS 'SELECT 1::bigint';
ALTER FUNCTION data_proxy.test_owner(jsonb) OWNER TO proxy_untrusted_owner;

-- Demonstrate that volatile executors cannot supply a stable foreign scan.
CREATE FUNCTION data_proxy.test_volatile(jsonb)
RETURNS TABLE(id bigint) LANGUAGE sql VOLATILE SECURITY DEFINER
SET search_path = pg_catalog AS 'SELECT 1::bigint';

-- Demonstrate that an immutable executor and a scalar executor are invalid too.
CREATE FUNCTION data_proxy.test_immutable(jsonb)
RETURNS TABLE(id bigint) LANGUAGE sql IMMUTABLE SECURITY DEFINER
SET search_path = pg_catalog AS 'SELECT 1::bigint';
CREATE FUNCTION data_proxy.test_scalar(jsonb)
RETURNS bigint LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog AS 'SELECT 1::bigint';

-- ==== Check: server and table options =========================================
-- HV00D = invalid option name. 22023 = invalid parameter value. 42501 = insufficient privilege.
SELECT data_proxy.test_error(
  'CREATE SERVER bad_option FOREIGN DATA WRAPPER pg_data_proxy OPTIONS (rows ''12'')', 'HV00D');
SELECT data_proxy.test_error(
  'CREATE FOREIGN TABLE missing_option(id bigint) SERVER pg_data_proxy_test', '22023');
SELECT data_proxy.test_error(
  'CREATE FOREIGN TABLE bad_option(id bigint) SERVER pg_data_proxy_test OPTIONS (unknown ''x'')', 'HV00D');
SELECT data_proxy.test_error(
  'CREATE FOREIGN TABLE bad_estimate(id bigint) SERVER pg_data_proxy_test OPTIONS (read_function ''data_proxy.test_rows'', rows ''NaN'')', '22023');
SELECT data_proxy.test_error(
  'CREATE FOREIGN TABLE bad_namespace(id bigint) SERVER pg_data_proxy_test OPTIONS (read_function ''public.test_rows'')', '42501');
SELECT data_proxy.test_error(
  'CREATE FOREIGN TABLE bad_security(id bigint) SERVER pg_data_proxy_test OPTIONS (read_function ''data_proxy.test_invoker'')', '42501');

SELECT data_proxy.test_error(
  'CREATE FOREIGN TABLE bad_owner(id bigint) SERVER pg_data_proxy_test OPTIONS (read_function ''data_proxy.test_owner'')', '42501');
SELECT data_proxy.test_error(
  'CREATE FOREIGN TABLE bad_volatility(id bigint) SERVER pg_data_proxy_test OPTIONS (read_function ''data_proxy.test_volatile'')', '42501');
SELECT data_proxy.test_error(
  'CREATE FOREIGN TABLE unqualified(id bigint) SERVER pg_data_proxy_test OPTIONS (read_function ''test_rows'')', '22023');
\echo ok - a server option, a missing option, an unknown option and a bad estimate are rejected
SELECT data_proxy.test_error(
  'CREATE FOREIGN TABLE bad_immutable(id bigint) SERVER pg_data_proxy_test OPTIONS (read_function ''data_proxy.test_immutable'')', '42501');
SELECT data_proxy.test_error(
  'CREATE FOREIGN TABLE bad_scalar(id bigint) SERVER pg_data_proxy_test OPTIONS (read_function ''data_proxy.test_scalar'')', '42501');
\echo ok - a reader outside data_proxy, with SECURITY INVOKER, with an untrusted owner, VOLATILE or unqualified is rejected
\echo ok - an IMMUTABLE reader and a reader that does not return a set are rejected

-- Demonstrate that an anonymous record lacks the required fixed row contract.
CREATE FUNCTION data_proxy.test_record(jsonb)
RETURNS SETOF record LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog AS 'SELECT 1::bigint';
SELECT data_proxy.test_error(
  'CREATE FOREIGN TABLE bad_record(id bigint) SERVER pg_data_proxy_test OPTIONS (read_function ''data_proxy.test_record'')', '22023');
\echo ok - a reader that returns an anonymous record is rejected

-- ==== Check: ordering and aggregation options =================================
SELECT data_proxy.test_error(
  'CREATE FOREIGN TABLE bad_ordering(id bigint) SERVER pg_data_proxy_test OPTIONS (read_function ''data_proxy.test_rows'', ordering ''sometimes'')', '42601');
SELECT data_proxy.test_error(
  'CREATE SERVER bad_ordering FOREIGN DATA WRAPPER pg_data_proxy OPTIONS (ordering ''true'')', 'HV00D');

SELECT data_proxy.test_error(
  'CREATE FOREIGN TABLE bad_aggregation(id bigint) SERVER pg_data_proxy_test OPTIONS (read_function ''data_proxy.test_rows'', aggregation ''sometimes'')', '42601');
SELECT data_proxy.test_error(
  'CREATE FOREIGN TABLE missing_aggregate(id bigint) SERVER pg_data_proxy_test OPTIONS (read_function ''data_proxy.test_rows'', aggregation ''true'')', '22023');
SELECT data_proxy.test_error(
  'CREATE FOREIGN TABLE bad_carrier(id bigint) SERVER pg_data_proxy_test OPTIONS (read_function ''data_proxy.test_rows'', aggregate_function ''data_proxy.test_rows'')', '22023');
SELECT data_proxy.test_error(
  'CREATE SERVER bad_aggregation FOREIGN DATA WRAPPER pg_data_proxy OPTIONS (aggregation ''true'')', 'HV00D');
SELECT data_proxy.test_error(
  'CREATE FOREIGN TABLE bad_pushdown(id bigint) SERVER pg_data_proxy_test OPTIONS (read_function ''data_proxy.test_rows'', pushdown ''sometimes'')', '42601');
-- defGetBoolean names the option in its own message, as every PostgreSQL foreign data wrapper does.
DO $$
BEGIN
  BEGIN
    CREATE FOREIGN TABLE bad_message(id bigint) SERVER pg_data_proxy_test OPTIONS (read_function 'data_proxy.test_rows', ordering 'sometimes');
  EXCEPTION WHEN syntax_error THEN
    IF SQLERRM <> 'ordering requires a Boolean value' THEN RAISE EXCEPTION 'unexpected message: %', SQLERRM; END IF;
    RETURN;
  END;
  RAISE EXCEPTION 'a bad ordering value was accepted';
END
$$;
\echo ok - ordering and aggregation reject non-boolean values, a missing aggregate_function and server scope

-- ==== Check: the unique_key option ============================================
SELECT data_proxy.test_error(
  'CREATE FOREIGN TABLE empty_key(id bigint) SERVER pg_data_proxy_test OPTIONS (read_function ''data_proxy.test_rows'', unique_key '''')', '22023');
SELECT data_proxy.test_error(
  'CREATE SERVER bad_key FOREIGN DATA WRAPPER pg_data_proxy OPTIONS (unique_key ''id'')', 'HV00D');
CREATE FOREIGN TABLE keyed(id bigint) SERVER pg_data_proxy_test OPTIONS (read_function 'data_proxy.test_rows', unique_key 'id');
SELECT data_proxy.test_error('ALTER FOREIGN TABLE keyed OPTIONS (ADD unique_key ''id'')', '42710');
ALTER FOREIGN TABLE keyed OPTIONS (SET unique_key 'missing');
SELECT data_proxy.test_error('SELECT id FROM keyed', '22023');
ALTER FOREIGN TABLE keyed OPTIONS (DROP unique_key);
DROP FOREIGN TABLE keyed;
\echo ok - unique_key rejects an empty value, server scope and a repeat, and a column that the table lacks raises 22023 at plan time

-- ==== Check: the rows estimate ================================================

CREATE FOREIGN TABLE valid_options(id bigint) SERVER pg_data_proxy_test
OPTIONS (read_function 'data_proxy.test_rows', rows '25');
SELECT data_proxy.test_error('ALTER FOREIGN TABLE valid_options OPTIONS (DROP read_function)', '22023');
\echo ok - dropping read_function is rejected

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

-- ==== Check: a repeated option and an unknown option name ======================
-- PostgreSQL rejects a repeat in one statement before the validator runs (42710), so the validator needs
-- no tracking of repeats. A bad value still raises 22023.
SELECT data_proxy.test_error(
  'CREATE FOREIGN TABLE repeated_rows(id bigint) SERVER pg_data_proxy_test OPTIONS (read_function ''data_proxy.test_rows'', rows ''1'', rows ''2'')', '42710');
SELECT data_proxy.test_error(
  'CREATE FOREIGN TABLE repeated_read(id bigint) SERVER pg_data_proxy_test OPTIONS (read_function ''data_proxy.test_rows'', read_function ''data_proxy.test_rows'')', '42710');
SELECT data_proxy.test_error(
  'CREATE FOREIGN TABLE repeated_key(id bigint) SERVER pg_data_proxy_test OPTIONS (read_function ''data_proxy.test_rows'', unique_key ''id'', unique_key ''id'')', '42710');
SELECT data_proxy.test_error(
  'CREATE FOREIGN TABLE repeated_ordering(id bigint) SERVER pg_data_proxy_test OPTIONS (read_function ''data_proxy.test_rows'', ordering ''true'', ordering ''false'')', '42710');
\echo ok - a repeated option in one statement is rejected by PostgreSQL (42710) for rows, read_function, unique_key and ordering

DO $$
DECLARE
  hint text;
  state text;
  case_item record;
BEGIN
  FOR case_item IN SELECT * FROM (VALUES ('rowz', 'rows'), ('read_functon', 'read_function'), ('unique_kay', 'unique_key'), ('orderin', 'ordering'),
      ('aggregate_fuction', 'aggregate_function'), ('pushdwn', 'pushdown')) AS v(typo, expected) LOOP
    BEGIN
      EXECUTE format('CREATE FOREIGN TABLE typo_table(id bigint) SERVER pg_data_proxy_test OPTIONS (read_function ''data_proxy.test_rows'', %I ''1'')', case_item.typo);
      RAISE EXCEPTION 'option % was accepted', case_item.typo;
    EXCEPTION WHEN OTHERS THEN
      GET STACKED DIAGNOSTICS hint = PG_EXCEPTION_HINT;
      state := SQLSTATE;
    END;
    IF state <> 'HV00D' OR hint IS DISTINCT FROM format('Perhaps you meant the option "%s".', case_item.expected) THEN
      RAISE EXCEPTION 'typo % gave state % and hint %', case_item.typo, state, hint;
    END IF;
  END LOOP;
  BEGIN
    CREATE FOREIGN TABLE far_typo(id bigint) SERVER pg_data_proxy_test OPTIONS (read_function 'data_proxy.test_rows', zzzzzzzz '1');
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS hint = PG_EXCEPTION_HINT;
    state := SQLSTATE;
  END;
  IF state <> 'HV00D' OR hint IS DISTINCT FROM '' THEN
    RAISE EXCEPTION 'an unrelated name gave state % and hint %', state, hint;
  END IF;
  BEGIN
    CREATE SERVER typo_server FOREIGN DATA WRAPPER pg_data_proxy OPTIONS (rows '1');
  EXCEPTION WHEN OTHERS THEN
    GET STACKED DIAGNOSTICS hint = PG_EXCEPTION_HINT;
    state := SQLSTATE;
  END;
  IF state <> 'HV00D' OR hint IS DISTINCT FROM 'Only a foreign table has options.' THEN
    RAISE EXCEPTION 'a server option gave state % and hint %', state, hint;
  END IF;
END
$$;
\echo ok - an unknown option name suggests the closest option, an unrelated name has no hint, and a server says that only a table has options

-- ==== Cleanup =================================================================

DROP FOREIGN TABLE valid_options;
DROP SERVER pg_data_proxy_test;
DROP FUNCTION public.test_rows(jsonb);
DROP FUNCTION data_proxy.test_rows(jsonb);
DROP FUNCTION data_proxy.test_invoker(jsonb);
DROP FUNCTION data_proxy.test_owner(jsonb);
DROP FUNCTION data_proxy.test_volatile(jsonb);
DROP FUNCTION data_proxy.test_immutable(jsonb);
DROP FUNCTION data_proxy.test_scalar(jsonb);
DROP FUNCTION data_proxy.test_record(jsonb);
DROP ROLE proxy_untrusted_owner;
DROP FUNCTION data_proxy.test_error(text, text);
DROP EXTENSION pg_data_proxy;
\o
SELECT 'pg_data_proxy options passed';
