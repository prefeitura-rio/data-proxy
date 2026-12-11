\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on

-- =============================================================================
-- ordering: ORDER BY reaches the reader only when the reader can honor it.
--
-- Proves:
--   * ORDER BY on a bigint or boolean column, with any direction and NULL placement
--     and up to two keys, is sent to the reader. PostgreSQL adds no Sort node and the
--     rows equal the native result.
--   * The reader gets no ordering key for: a collated text key, a cast key, a mixed key
--     list, a foreign table with ordering 'false' or no ordering option, a custom
--     operator class, a reader column of another type, or a renamed reader column.
--   * A dropped foreign column does not disturb the ordering match.
--   * EXPLAIN never runs the reader. An ordered rescan keeps every row.
--
-- Needs:  only the extension. No application, no DuckDB.
-- Output: each `ok - ...` line in expected/ordering.out is one passed group of checks.
-- Reading: `assert_order(spec, projection, remote)` compares the rows with the native
--         table and requires a Sort node only when `remote` is false.
-- =============================================================================

-- Silence query output. \echo labels still print, because \echo ignores \o.
\o /dev/null
SET client_min_messages = warning;

-- ==== Fixture =================================================================
CREATE EXTENSION pg_data_proxy;
CREATE SERVER proxy_ordering FOREIGN DATA WRAPPER pg_data_proxy;
CREATE TABLE public.order_reference(id bigint, flag boolean, payload text);
INSERT INTO public.order_reference VALUES
  (3,NULL,'three'), (1,true,'one'), (NULL,false,'nil'), (1,false,'other'),
  (2,true,'two'), ('-9223372036854775808',true,'min'), ('9223372036854775807',false,'max');

-- Reader: records the request and sorts like the request says, over the native table.
CREATE FUNCTION data_proxy.order_rows(request jsonb)
RETURNS TABLE(id bigint, flag boolean, payload text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
  item jsonb;
  ordering text[] := ARRAY[]::text[];
BEGIN
  IF current_setting('test.order_block', true) = 'true' THEN
    RAISE EXCEPTION 'reader ran during planning';
  END IF;
  PERFORM set_config('test.order_request', request::text, false);
  FOR item IN SELECT jsonb_array_elements(request -> 'order_by') LOOP
    ordering := array_append(ordering, format('%I %s NULLS %s', item ->> 'column',
      item ->> 'direction', item ->> 'nulls'));
  END LOOP;
  RETURN QUERY EXECUTE 'SELECT * FROM public.order_reference' ||
    CASE WHEN cardinality(ordering) = 0 THEN '' ELSE ' ORDER BY ' || array_to_string(ordering, ', ') END;
END
$$;
CREATE FOREIGN TABLE public.fdw_order(id bigint, flag boolean, payload text)
SERVER proxy_ordering OPTIONS (read_function 'data_proxy.order_rows', ordering 'true');

-- Helper: compare row order and Sort placement with the native PostgreSQL table.
CREATE FUNCTION data_proxy.assert_order(spec text, projection text, remote boolean, filter text DEFAULT '')
RETURNS void LANGUAGE plpgsql AS $$
DECLARE
  actual jsonb;
  expected jsonb;
  plan jsonb;
  query text := format('SELECT %s AS value FROM public.fdw_order %s ORDER BY %s', projection, filter, spec);
BEGIN
  EXECUTE 'SELECT jsonb_agg(value) FROM (' || query || ') r' INTO actual;
  EXECUTE 'SELECT jsonb_agg(value) FROM (' || replace(query, 'public.fdw_order', 'public.order_reference') || ') r' INTO expected;
  IF actual IS DISTINCT FROM expected THEN
    RAISE EXCEPTION 'order mismatch for %: % versus %', spec, actual, expected;
  END IF;
  EXECUTE 'EXPLAIN (FORMAT JSON) ' || query INTO plan;
  IF jsonb_path_exists(plan, '$.** ? (@."Node Type" == "Sort")') = remote THEN
    RAISE EXCEPTION 'wrong sort placement for %: %', spec, plan;
  END IF;
END
$$;

-- ==== Check: orderings that the reader honors =================================
SELECT data_proxy.assert_order('id ASC NULLS LAST', 'id', true);
SELECT data_proxy.assert_order('id DESC NULLS FIRST', 'id', true);
SELECT data_proxy.assert_order('id ASC NULLS FIRST', 'id', true);
SELECT data_proxy.assert_order('id DESC NULLS LAST', 'id', true);
SELECT data_proxy.assert_order('flag ASC NULLS LAST', 'flag', true);
SELECT data_proxy.assert_order('flag DESC NULLS FIRST', 'flag', true);
SELECT data_proxy.assert_order('id ASC NULLS LAST, flag DESC NULLS FIRST', 'jsonb_build_array(id,flag)', true);
SELECT data_proxy.assert_order('id DESC NULLS LAST', 'id', true, 'WHERE length(payload) > 3');
\echo ok - bigint and boolean keys, both directions, both NULL placements and a filter send no local Sort
SELECT data_proxy.assert_order('payload COLLATE "C"', 'payload COLLATE "C"', false);
SELECT data_proxy.assert_order('id::numeric', 'id::numeric', false);
SELECT data_proxy.assert_order('id ASC, payload COLLATE "C"', 'id', false);
\echo ok - a collated text key, a cast key and a mixed key list keep a local Sort
ALTER FOREIGN TABLE public.fdw_order OPTIONS (SET ordering 'false');
SELECT data_proxy.assert_order('id ASC NULLS LAST', 'id', false);
ALTER FOREIGN TABLE public.fdw_order OPTIONS (DROP ordering);
SELECT data_proxy.assert_order('flag DESC NULLS FIRST', 'flag', false);
\echo ok - ordering false and a missing ordering option keep a local Sort
ALTER FOREIGN TABLE public.fdw_order OPTIONS (ADD ordering 'true');
SET test.order_block = 'true';
EXPLAIN (FORMAT JSON) SELECT id FROM public.fdw_order ORDER BY id;
RESET test.order_block;
\echo ok - EXPLAIN of an ordered scan does not run the reader

-- ==== Check: readers that cannot establish the order ==========================

-- Nonstandard operator families must keep their sort in PostgreSQL.
CREATE OPERATOR public.#< (LEFTARG=bigint, RIGHTARG=bigint, FUNCTION=pg_catalog.int8lt);
CREATE OPERATOR CLASS public.proxy_order_ops FOR TYPE bigint USING btree AS
  OPERATOR 1 public.#<, OPERATOR 3 pg_catalog.=, OPERATOR 5 pg_catalog.>,
  FUNCTION 1 pg_catalog.btint8cmp(bigint,bigint);
SELECT data_proxy.assert_order('id USING OPERATOR(public.#<)', 'id', false);
DROP OPERATOR CLASS public.proxy_order_ops USING btree;
DROP OPERATOR FAMILY public.proxy_order_ops USING btree;
DROP OPERATOR public.#< (bigint,bigint);
\echo ok - a custom operator class keeps a local Sort

-- Callback carriers with different types cannot establish the table's order.
CREATE FUNCTION data_proxy.order_text(jsonb) RETURNS TABLE(id text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog AS 'SELECT ''2''::text UNION ALL SELECT ''10''';
CREATE FOREIGN TABLE public.fdw_order_carrier(id bigint) SERVER proxy_ordering
OPTIONS (read_function 'data_proxy.order_text', ordering 'true');

-- Check that an incompatible callback retains a local Sort node.
DO $$
DECLARE plan jsonb;
BEGIN
  EXECUTE 'EXPLAIN (FORMAT JSON) SELECT id FROM public.fdw_order_carrier ORDER BY id' INTO plan;
  IF NOT jsonb_path_exists(plan, '$.** ? (@."Node Type" == "Sort")') THEN
    RAISE EXCEPTION 'incompatible callback lost its local sort: %', plan;
  END IF;
END
$$;
DROP FOREIGN TABLE public.fdw_order_carrier;
DROP FUNCTION data_proxy.order_text(jsonb);
\echo ok - a reader column of another type keeps a local Sort

CREATE FOREIGN TABLE public.fdw_order_name(number bigint, flag boolean, payload text)
SERVER proxy_ordering OPTIONS (read_function 'data_proxy.order_rows', ordering 'true');
CREATE FOREIGN TABLE public.fdw_order_drop(id bigint, obsolete text, flag boolean, payload text)
SERVER proxy_ordering OPTIONS (read_function 'data_proxy.order_rows', ordering 'true');
ALTER FOREIGN TABLE public.fdw_order_drop DROP COLUMN obsolete;

-- Match callback columns by live ordinal and require the same output names.
DO $$
DECLARE plan jsonb;
BEGIN
  EXECUTE 'EXPLAIN (FORMAT JSON) SELECT number FROM public.fdw_order_name ORDER BY number' INTO plan;
  IF NOT jsonb_path_exists(plan, '$.** ? (@."Node Type" == "Sort")') THEN
    RAISE EXCEPTION 'renamed callback column lost its local sort: %', plan;
  END IF;
  EXECUTE 'EXPLAIN (FORMAT JSON) SELECT flag FROM public.fdw_order_drop ORDER BY flag' INTO plan;
  IF jsonb_path_exists(plan, '$.** ? (@."Node Type" == "Sort")') THEN
    RAISE EXCEPTION 'dropped attribute prevented compatible ordering: %', plan;
  END IF;
END
$$;
SELECT flag FROM public.fdw_order_drop ORDER BY flag;
\echo ok - a renamed reader column keeps a local Sort, and a dropped foreign column still matches
DROP FOREIGN TABLE public.fdw_order_name, public.fdw_order_drop;

-- ==== Check: ordered rescan and request encoding ==============================

-- Ordered rescans must retain all rows and their current execution state.
SET enable_material = off;
DO $$
DECLARE total bigint; amount numeric;
BEGIN
  SELECT count(*), sum(id) INTO total, amount FROM generate_series(1,2) AS outer_rows
  CROSS JOIN LATERAL (SELECT id FROM public.fdw_order ORDER BY id OFFSET outer_rows * 0) AS inner_rows;
  IF total <> 14 OR amount <> 12 THEN
    RAISE EXCEPTION 'ordered rescan lost rows: %, %', total, amount;
  END IF;
END
$$;
\echo ok - an ordered nested-loop rescan keeps every row
RESET enable_material;

-- Assert the encoded ordering request for each direction and NULL placement, on both key types.
DO $$
DECLARE
  item record;
BEGIN
  FOR item IN SELECT * FROM (VALUES
    ('id ASC NULLS LAST', 'id', 'bigint', 'asc', 'last'), ('id ASC NULLS FIRST', 'id', 'bigint', 'asc', 'first'),
    ('id DESC NULLS LAST', 'id', 'bigint', 'desc', 'last'), ('id DESC NULLS FIRST', 'id', 'bigint', 'desc', 'first'),
    ('flag ASC NULLS LAST', 'flag', 'boolean', 'asc', 'last'), ('flag DESC NULLS FIRST', 'flag', 'boolean', 'desc', 'first')
  ) AS v(spec, column_name, type_name, direction, nulls) LOOP
    EXECUTE 'SELECT * FROM public.fdw_order ORDER BY ' || item.spec;
    IF current_setting('test.order_request')::jsonb IS DISTINCT FROM jsonb_build_object('operation', 'scan', 'version', 3, 'order_by', jsonb_build_array(
        jsonb_build_object('column', item.column_name, 'type', item.type_name, 'direction', item.direction, 'nulls', item.nulls))) THEN
      RAISE EXCEPTION 'ordering request for % changed: %', item.spec, current_setting('test.order_request');
    END IF;
  END LOOP;
  -- Two keys keep their order in the request.
  EXECUTE 'SELECT * FROM public.fdw_order ORDER BY id ASC NULLS LAST, flag DESC NULLS FIRST';
  IF current_setting('test.order_request')::jsonb -> 'order_by' IS DISTINCT FROM '[{"column":"id","type":"bigint","direction":"asc","nulls":"last"},{"column":"flag","type":"boolean","direction":"desc","nulls":"first"}]'::jsonb THEN
    RAISE EXCEPTION 'two-key ordering request changed: %', current_setting('test.order_request');
  END IF;
  -- An unordered scan sends no ordering key, and an unsupported key sends none either.
  EXECUTE 'SELECT * FROM public.fdw_order';
  IF current_setting('test.order_request')::jsonb IS DISTINCT FROM '{"operation":"scan","version":3}'::jsonb THEN
    RAISE EXCEPTION 'an unordered scan sent an ordering key: %', current_setting('test.order_request');
  END IF;
  EXECUTE 'SELECT * FROM public.fdw_order ORDER BY payload COLLATE "C"';
  IF current_setting('test.order_request')::jsonb IS DISTINCT FROM '{"operation":"scan","version":3}'::jsonb THEN
    RAISE EXCEPTION 'an unsupported key reached the reader: %', current_setting('test.order_request');
  END IF;
END
$$;
\echo ok - the request carries column, type, direction and NULL placement for 6 orderings and 2 keys, and nothing for unsupported keys

-- ==== Check: a volatile key stays local, and a constant key over UNION ALL children ===
-- ORDER BY id, random() has a volatile second key. PostgreSQL cannot give it to the reader, so the whole order stays
-- local and the reader gets no ordering key at all. The rows still come back sorted by id.
DO $$
DECLARE
  rows_actual jsonb;
BEGIN
  SELECT jsonb_agg(id) INTO rows_actual FROM (SELECT id FROM public.fdw_order ORDER BY id NULLS LAST, random()) r;
  IF rows_actual IS DISTINCT FROM (SELECT jsonb_agg(id ORDER BY id NULLS LAST) FROM public.order_reference) THEN
    RAISE EXCEPTION 'a volatile second key changed the rows: %', rows_actual;
  END IF;
  IF current_setting('test.order_request')::jsonb IS DISTINCT FROM '{"operation":"scan","version":3}'::jsonb THEN
    RAISE EXCEPTION 'a volatile key reached the reader: %', current_setting('test.order_request');
  END IF;
END
$$;
\echo ok - ORDER BY id, random() stays local and sends no ordering key

-- A constant key in the children of a UNION ALL gives each child an ordering key that has no column. The result must
-- equal the native result, and no child may send a key that names a constant.
DO $$
DECLARE
  actual jsonb;
  expected jsonb;
BEGIN
  SELECT jsonb_agg(v ORDER BY v) INTO actual FROM (
    SELECT id AS v FROM public.fdw_order UNION ALL SELECT id FROM public.fdw_order) r;
  SELECT jsonb_agg(v ORDER BY v) INTO expected FROM (
    SELECT id AS v FROM public.order_reference UNION ALL SELECT id FROM public.order_reference) r;
  IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION 'union all rows differ: % versus %', actual, expected; END IF;

  SELECT jsonb_agg(k || ':' || coalesce(v::text, 'null') ORDER BY k, v) INTO actual FROM (
    SELECT 1 AS k, id AS v FROM public.fdw_order UNION ALL SELECT 2, id FROM public.fdw_order ORDER BY 1, 2) r;
  SELECT jsonb_agg(k || ':' || coalesce(v::text, 'null') ORDER BY k, v) INTO expected FROM (
    SELECT 1 AS k, id AS v FROM public.order_reference UNION ALL SELECT 2, id FROM public.order_reference ORDER BY 1, 2) r;
  IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION 'constant-key union rows differ: % versus %', actual, expected; END IF;

  IF jsonb_path_exists(current_setting('test.order_request')::jsonb, '$.order_by[*] ? (@.column == "k")') THEN
    RAISE EXCEPTION 'a constant key reached the reader: %', current_setting('test.order_request');
  END IF;
END
$$;
\echo ok - ORDER BY a constant over UNION ALL children matches the native result and sends no constant key

-- ==== Cleanup =================================================================
DROP FUNCTION data_proxy.assert_order(text,text,boolean,text);
DROP FOREIGN TABLE public.fdw_order;
DROP FUNCTION data_proxy.order_rows(jsonb);
DROP TABLE public.order_reference;
DROP SERVER proxy_ordering;
DROP EXTENSION pg_data_proxy;
\o
SELECT 'pg_data_proxy ordering passed';
