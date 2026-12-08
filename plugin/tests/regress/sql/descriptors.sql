\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages = warning;
CREATE EXTENSION pg_data_proxy;
CREATE SERVER pg_data_proxy_test FOREIGN DATA WRAPPER pg_data_proxy;

-- Assert that a command fails with the expected SQLSTATE and message pattern.
CREATE FUNCTION data_proxy.test_expect(command text, expected_state text, pattern text)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  BEGIN
    EXECUTE command;
  EXCEPTION WHEN OTHERS THEN
    IF SQLSTATE = expected_state AND SQLERRM LIKE pattern THEN
      RETURN;
    END IF;
    RAISE EXCEPTION 'unexpected error % (%) for: %', SQLSTATE, SQLERRM, command;
  END;
  RAISE EXCEPTION 'command did not fail: %', command;
END
$$;

-- Create a trusted reader from a column list and a VALUES body.
CREATE FUNCTION data_proxy.test_reader(name text, columns text, body text)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE format(
    'CREATE FUNCTION data_proxy.%I(jsonb) RETURNS TABLE(%s) LANGUAGE sql STABLE SECURITY DEFINER '
    'SET search_path = pg_catalog AS %L', name, columns, body);
END
$$;

-- Valid readers keep their approved conversions.
SELECT data_proxy.test_reader('d_valid', 'id bigint, label text, amount numeric, body text',
  $$SELECT * FROM (VALUES (1::bigint, 'a'::text, 1.239::numeric, '{"k":[1]}'::text),
    (2::bigint, NULL::text, NULL::numeric, NULL::text)) AS v$$);
CREATE FOREIGN TABLE public.d_valid(id bigint, label text, amount numeric(5,2), body jsonb)
SERVER pg_data_proxy_test OPTIONS (read_function 'data_proxy.d_valid');
SELECT data_proxy.test_reader('d_overflow', 'amount numeric', 'SELECT 1234.5::numeric');
CREATE FOREIGN TABLE public.d_overflow(amount numeric(5,2))
SERVER pg_data_proxy_test OPTIONS (read_function 'data_proxy.d_overflow');
SELECT data_proxy.test_reader('d_dropped', 'id bigint, label text',
  $$SELECT 1::bigint, 'kept'::text$$);
CREATE FOREIGN TABLE public.d_dropped(id bigint, junk text, label text)
SERVER pg_data_proxy_test OPTIONS (read_function 'data_proxy.d_dropped');
ALTER FOREIGN TABLE public.d_dropped DROP COLUMN junk;
SELECT data_proxy.test_reader('d_collate', 'label text', $$SELECT * FROM (VALUES ('a'::text), ('B'::text)) AS v$$);
CREATE FOREIGN TABLE public.d_collate(label text COLLATE "C")
SERVER pg_data_proxy_test OPTIONS (read_function 'data_proxy.d_collate');

-- Incompatible readers must fail before any row, including an empty result.
SELECT data_proxy.test_reader('d_swapped', 'b text, a text', $$SELECT 'x'::text, 'y'::text$$);
CREATE FOREIGN TABLE public.d_swapped(a text, b text)
SERVER pg_data_proxy_test OPTIONS (read_function 'data_proxy.d_swapped');
SELECT data_proxy.test_reader('d_retyped', 'id text', $$SELECT '1'::text$$);
CREATE FOREIGN TABLE public.d_retyped(id bigint)
SERVER pg_data_proxy_test OPTIONS (read_function 'data_proxy.d_retyped');
SELECT data_proxy.test_reader('d_empty', 'id text', 'SELECT NULL::text WHERE false');
CREATE FOREIGN TABLE public.d_empty(id bigint)
SERVER pg_data_proxy_test OPTIONS (read_function 'data_proxy.d_empty');
SELECT data_proxy.test_reader('d_renamed', 'identifier bigint', 'SELECT 1::bigint');
CREATE FOREIGN TABLE public.d_renamed(id bigint)
SERVER pg_data_proxy_test OPTIONS (read_function 'data_proxy.d_renamed');
SELECT data_proxy.test_reader('d_integer', 'id integer', 'SELECT 1');
CREATE FOREIGN TABLE public.d_integer(id bigint)
SERVER pg_data_proxy_test OPTIONS (read_function 'data_proxy.d_integer');
SELECT data_proxy.test_reader('d_text_numeric', 'amount text', $$SELECT '1.5'::text$$);
CREATE FOREIGN TABLE public.d_text_numeric(amount numeric)
SERVER pg_data_proxy_test OPTIONS (read_function 'data_proxy.d_text_numeric');
SELECT data_proxy.test_reader('d_replaced', 'id bigint', 'SELECT 1::bigint');
CREATE FOREIGN TABLE public.d_replaced(id bigint)
SERVER pg_data_proxy_test OPTIONS (read_function 'data_proxy.d_replaced');

DO $$
DECLARE
  value jsonb;
BEGIN
  SELECT jsonb_agg(to_jsonb(t) ORDER BY id) INTO value FROM public.d_valid AS t;
  IF value <> '[{"id":1,"label":"a","amount":1.24,"body":{"k":[1]}},{"id":2,"label":null,"amount":null,"body":null}]'::jsonb THEN
    RAISE EXCEPTION 'valid reader changed: %', value;
  END IF;
  PERFORM data_proxy.test_expect('SELECT * FROM public.d_overflow', '22003', '%numeric field overflow%');
  SELECT jsonb_agg(to_jsonb(t)) INTO value FROM public.d_dropped AS t;
  IF value <> '[{"id":1,"label":"kept"}]'::jsonb THEN
    RAISE EXCEPTION 'dropped foreign column broke the reader: %', value;
  END IF;
  IF (SELECT string_agg(label, ',' ORDER BY label) FROM public.d_collate) <> 'B,a' THEN
    RAISE EXCEPTION 'foreign column collation was not applied';
  END IF;
  PERFORM data_proxy.test_expect('SELECT * FROM public.d_swapped', '42804', '%reader column 1 "b"%foreign table column "a"%');
  PERFORM data_proxy.test_expect('SELECT * FROM public.d_retyped', '42804', '%reader column 1 "id"%foreign table column "id"%');
  PERFORM data_proxy.test_expect('SELECT * FROM public.d_empty', '42804', '%reader column 1 "id"%foreign table column "id"%');
  PERFORM data_proxy.test_expect('SELECT * FROM public.d_renamed', '42804', '%reader column 1 "identifier"%foreign table column "id"%');
  PERFORM data_proxy.test_expect('SELECT * FROM public.d_integer', '42804', '%reader column 1 "id"%foreign table column "id"%');
  PERFORM data_proxy.test_expect('SELECT * FROM public.d_text_numeric', '42804', '%reader column 1 "amount"%foreign table column "amount"%');
  -- A reader that returns no column also fails, with the existing width message.
  PERFORM data_proxy.test_expect('SELECT count(*) FROM public.d_swapped', '42804', '%reader column 1 "b"%');
END
$$;

-- A prepared statement must see a reader that is dropped and recreated with another type.
PREPARE d_replaced_scan AS SELECT count(*) FROM public.d_replaced;
EXECUTE d_replaced_scan;
DROP FUNCTION data_proxy.d_replaced(jsonb);
SELECT data_proxy.test_reader('d_replaced', 'id text', $$SELECT '1'::text$$);
DO $$
BEGIN
  PERFORM data_proxy.test_expect('EXECUTE d_replaced_scan', '42804', '%reader column 1 "id"%foreign table column "id"%');
END
$$;
DEALLOCATE d_replaced_scan;

DROP FOREIGN TABLE public.d_valid, public.d_overflow, public.d_dropped, public.d_collate,
  public.d_swapped, public.d_retyped, public.d_empty, public.d_renamed, public.d_integer,
  public.d_text_numeric, public.d_replaced;
DROP FUNCTION data_proxy.d_valid(jsonb), data_proxy.d_overflow(jsonb), data_proxy.d_dropped(jsonb),
  data_proxy.d_collate(jsonb), data_proxy.d_swapped(jsonb), data_proxy.d_retyped(jsonb),
  data_proxy.d_empty(jsonb), data_proxy.d_renamed(jsonb), data_proxy.d_integer(jsonb),
  data_proxy.d_text_numeric(jsonb), data_proxy.d_replaced(jsonb);
DROP FUNCTION data_proxy.test_reader(text, text, text);
DROP FUNCTION data_proxy.test_expect(text, text, text);
DROP SERVER pg_data_proxy_test;
DROP EXTENSION pg_data_proxy;
\o
SELECT 'pg_data_proxy descriptors passed';
