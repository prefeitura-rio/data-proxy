\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages = warning;
CREATE EXTENSION pg_data_proxy;
CREATE SERVER pg_data_proxy_test FOREIGN DATA WRAPPER pg_data_proxy;

-- Assert that a SQL command fails with the expected SQLSTATE.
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

-- Demonstrate that an anonymous record lacks the required fixed row contract.
CREATE FUNCTION data_proxy.test_record(jsonb)
RETURNS SETOF record LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog AS 'SELECT 1::bigint';
SELECT data_proxy.test_error(
  'CREATE FOREIGN TABLE bad_record(id bigint) SERVER pg_data_proxy_test OPTIONS (read_function ''data_proxy.test_record'')', '22023');

SELECT data_proxy.test_error(
  'CREATE FOREIGN TABLE bad_ordering(id bigint) SERVER pg_data_proxy_test OPTIONS (read_function ''data_proxy.test_rows'', ordering ''sometimes'')', '22023');
SELECT data_proxy.test_error(
  'CREATE SERVER bad_ordering FOREIGN DATA WRAPPER pg_data_proxy OPTIONS (ordering ''true'')', 'HV00D');

SELECT data_proxy.test_error(
  'CREATE FOREIGN TABLE bad_aggregation(id bigint) SERVER pg_data_proxy_test OPTIONS (read_function ''data_proxy.test_rows'', aggregation ''sometimes'')', '22023');
SELECT data_proxy.test_error(
  'CREATE FOREIGN TABLE missing_aggregate(id bigint) SERVER pg_data_proxy_test OPTIONS (read_function ''data_proxy.test_rows'', aggregation ''true'')', '22023');
SELECT data_proxy.test_error(
  'CREATE FOREIGN TABLE bad_carrier(id bigint) SERVER pg_data_proxy_test OPTIONS (read_function ''data_proxy.test_rows'', aggregate_function ''data_proxy.test_rows'')', '22023');
SELECT data_proxy.test_error(
  'CREATE SERVER bad_aggregation FOREIGN DATA WRAPPER pg_data_proxy OPTIONS (aggregation ''true'')', 'HV00D');

CREATE FOREIGN TABLE valid_options(id bigint) SERVER pg_data_proxy_test
OPTIONS (read_function 'data_proxy.test_rows', rows '25');
SELECT data_proxy.test_error('ALTER FOREIGN TABLE valid_options OPTIONS (DROP read_function)', '22023');

-- ALTER must preserve validation rather than accepting non-finite or partial numbers.
DO $$
DECLARE value text;
BEGIN
  FOREACH value IN ARRAY ARRAY['NaN','Infinity','-Infinity','-1','',' 12','12 ',E'12\t','1e9999','-1e9999','1e-9999','12rows','rows','1,5','+Infinity','nan'] LOOP
    PERFORM data_proxy.test_error(format('ALTER FOREIGN TABLE valid_options OPTIONS (SET rows %L)',value),'22023');
  END LOOP;
END
$$;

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
SELECT data_proxy.test_error('ALTER FOREIGN TABLE valid_options OPTIONS (ADD rows ''1'')','42710');
ALTER FOREIGN TABLE valid_options OPTIONS (SET rows '1e3');
ALTER FOREIGN TABLE valid_options OPTIONS (SET rows '25');
SELECT data_proxy.test_error('INSERT INTO valid_options VALUES (2)', '0A000');
SELECT data_proxy.test_error('UPDATE valid_options SET id=2', '0A000');
SELECT data_proxy.test_error('DELETE FROM valid_options', '0A000');
DROP FOREIGN TABLE valid_options;
DROP SERVER pg_data_proxy_test;
DROP FUNCTION public.test_rows(jsonb);
DROP FUNCTION data_proxy.test_rows(jsonb);
DROP FUNCTION data_proxy.test_invoker(jsonb);
DROP FUNCTION data_proxy.test_owner(jsonb);
DROP FUNCTION data_proxy.test_volatile(jsonb);
DROP FUNCTION data_proxy.test_record(jsonb);
DROP ROLE proxy_untrusted_owner;
DROP FUNCTION data_proxy.test_error(text, text);
DROP EXTENSION pg_data_proxy;
\o
SELECT 'pg_data_proxy options passed';
