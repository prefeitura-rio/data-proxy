\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on

-- =============================================================================
-- escapes: column names with JSON escapes reach the reader exactly.
--
-- Proves:
--   * Five column names that need escaping (quote and backslash, tab, newline, control
--     byte 0x01, non-ASCII with an emoji) decode to the exact catalog name in the
--     scan, array predicate, ordering and aggregate requests.
--   * NULL and both int64 bounds stay exact strings inside an array predicate.
--   * An empty array stays an empty JSON array.
--
-- Needs:  only the extension. No application, no DuckDB.
-- Output: each `ok - ...` line in expected/escapes.out is one passed group of checks.
-- =============================================================================

SET client_min_messages = warning;

-- ==== Fixture =================================================================
CREATE EXTENSION pg_data_proxy;
CREATE SERVER proxy_escapes FOREIGN DATA WRAPPER pg_data_proxy;

-- Five column names that need JSON escapes: a quote with a backslash, a tab, a newline,
-- a control byte below 0x20 and non-ASCII text. The file holds only printable text.
CREATE TABLE public.escape_names(position int PRIMARY KEY, name text NOT NULL);
INSERT INTO public.escape_names VALUES
  (1, 'od"d' || chr(92) || 'n'),
  (2, 'tab' || chr(9) || 'name'),
  (3, 'new' || chr(10) || 'line'),
  (4, 'ctl' || chr(1) || 'byte'),
  (5, 'h' || chr(233) || 'llo ' || chr(128512));

-- Create a reader that records its request. Its result columns carry the same names as the foreign table.
DO $$
DECLARE
  columns text;
BEGIN
  SELECT string_agg(format('%I bigint', name), ', ' ORDER BY position) INTO columns FROM public.escape_names;
  EXECUTE format($f$
    CREATE FUNCTION data_proxy.escape_read(request jsonb) RETURNS TABLE(%s)
    LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $body$
    BEGIN
      PERFORM set_config('test.escape_request', request::text, false);
      RETURN QUERY SELECT 1::bigint, 2::bigint, 3::bigint, 4::bigint, 5::bigint;
    END $body$ $f$, columns);
  EXECUTE format($f$
    CREATE FUNCTION data_proxy.escape_aggregate(request jsonb) RETURNS TABLE(result text[])
    LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $body$
    BEGIN
      PERFORM set_config('test.escape_request', request::text, false);
      -- Return the width of the request: group keys, then aggregates, as the plan expects.
      RETURN QUERY SELECT array_fill('1'::text, ARRAY[coalesce(jsonb_array_length(request -> 'group_by'), 0) + jsonb_array_length(request -> 'aggregates')]);
    END $body$ $f$);
  EXECUTE format($f$CREATE FOREIGN TABLE public.escape_rows(%s) SERVER proxy_escapes
    OPTIONS (read_function 'data_proxy.escape_read', ordering 'true',
      aggregate_function 'data_proxy.escape_aggregate', aggregation 'true')$f$, columns);
END $$;

-- Return the recorded request and the catalog name of one column, then compare them as jsonb.
-- jsonb equality proves that the escaped name decodes to the exact catalog name.
CREATE FUNCTION public.escape_name(p_position int) RETURNS text LANGUAGE sql STABLE AS
  'SELECT name FROM public.escape_names WHERE position = p_position';
CREATE FUNCTION public.escape_check(p_label text, p_expected jsonb) RETURNS void LANGUAGE plpgsql AS $$
DECLARE actual jsonb := current_setting('test.escape_request')::jsonb;
BEGIN
  IF actual IS DISTINCT FROM p_expected THEN
    RAISE EXCEPTION '% request differs: % versus %', p_label, actual, p_expected;
  END IF;
END $$;


-- ==== Check: predicates =======================================================
-- Predicates carry each name as a column and as exact values. NULL and the int64 bounds stay exact.
DO $$
DECLARE
  item record;
BEGIN
  FOR item IN SELECT position, name FROM public.escape_names ORDER BY position LOOP
    EXECUTE format('SELECT * FROM public.escape_rows WHERE %I = %s', item.name, item.position * 1000);
    PERFORM public.escape_check('predicate ' || item.position,
      jsonb_build_object('operation', 'scan', 'version', 1, 'predicates', jsonb_build_array(
        jsonb_build_object('column', item.name, 'operator', 'eq', 'type', 'bigint', 'value', (item.position * 1000)::text))));
  END LOOP;
END $$;
\echo ok - an equality predicate carries each of the 5 escaped names exactly

-- An array predicate keeps NULL and both int64 bounds as exact strings under an escaped name.
DO $$
DECLARE
  name text := public.escape_name(1);
BEGIN
  EXECUTE format('SELECT * FROM public.escape_rows WHERE %I = ANY (ARRAY[-9223372036854775808, NULL, 9223372036854775807]::bigint[])', name);
  PERFORM public.escape_check('array predicate',
    jsonb_build_object('operation', 'scan', 'version', 1, 'predicates', jsonb_build_array(
      jsonb_build_object('column', name, 'operator', 'eq_any', 'type', 'bigint',
        'value', jsonb_build_array('-9223372036854775808', NULL, '9223372036854775807')))));
  EXECUTE format('SELECT * FROM public.escape_rows WHERE %I <> ALL (ARRAY[]::bigint[])', name);
  PERFORM public.escape_check('empty array predicate',
    jsonb_build_object('operation', 'scan', 'version', 1, 'predicates', jsonb_build_array(
      jsonb_build_object('column', name, 'operator', 'neq_all', 'type', 'bigint', 'value', jsonb_build_array()))));
END $$;
\echo ok - an array predicate keeps NULL and both int64 bounds exact, and an empty array stays empty


-- ==== Check: ordering =========================================================
-- An ordering key carries the escaped name with explicit direction and NULL placement.
DO $$
DECLARE
  item record;
BEGIN
  FOR item IN SELECT position, name FROM public.escape_names ORDER BY position LOOP
    EXECUTE format('SELECT * FROM public.escape_rows ORDER BY %I DESC NULLS FIRST', item.name);
    PERFORM public.escape_check('order ' || item.position,
      jsonb_build_object('operation', 'scan', 'version', 1, 'order_by', jsonb_build_array(
        jsonb_build_object('column', item.name, 'type', 'bigint', 'direction', 'desc', 'nulls', 'first'))));
  END LOOP;
END $$;
\echo ok - an ordering key carries each of the 5 escaped names with direction and NULL placement


-- ==== Check: aggregates =======================================================
-- An aggregate carries escaped names as the group key and as the aggregated column.
DO $$
DECLARE
  group_name text := public.escape_name(2);
  value_name text := public.escape_name(4);
  result record;
BEGIN
  EXECUTE format('SELECT %1$I, count(*), sum(%2$I) FROM public.escape_rows GROUP BY %1$I', group_name, value_name);
  PERFORM public.escape_check('aggregate',
    jsonb_build_object('operation', 'aggregate', 'version', 1,
      'group_by', jsonb_build_array(jsonb_build_object('column', group_name, 'type', 'bigint')),
      'aggregates', jsonb_build_array(
        jsonb_build_object('function', 'count'),
        jsonb_build_object('function', 'sum', 'column', value_name, 'type', 'bigint'))));
  -- A name with a quote and a backslash also works as a whole-row count input and a predicate together.
  EXECUTE format('SELECT count(*) FROM public.escape_rows WHERE %I > 0', public.escape_name(1));
  PERFORM public.escape_check('aggregate predicate',
    jsonb_build_object('operation', 'aggregate', 'version', 1, 'group_by', jsonb_build_array(),
      'predicates', jsonb_build_array(jsonb_build_object('column', public.escape_name(1), 'operator', 'gt', 'type', 'bigint', 'value', '0')),
      'aggregates', jsonb_build_array(jsonb_build_object('function', 'count'))));
END $$;
\echo ok - an aggregate carries an escaped group key, an escaped sum column and an escaped predicate


-- ==== Cleanup =================================================================
DROP FOREIGN TABLE public.escape_rows;
DROP FUNCTION data_proxy.escape_read(jsonb), data_proxy.escape_aggregate(jsonb);
DROP FUNCTION public.escape_check(text, jsonb), public.escape_name(int);
DROP TABLE public.escape_names;
DROP SERVER proxy_escapes;
DROP EXTENSION pg_data_proxy;
SELECT 'pg_data_proxy escapes passed';
