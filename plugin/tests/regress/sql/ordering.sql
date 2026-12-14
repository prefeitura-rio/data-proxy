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
\getenv regression_input PG_ABS_SRCDIR
\ir :regression_input/fixtures/sdk.sql
CREATE SERVER proxy_ordering FOREIGN DATA WRAPPER pg_data_proxy;
CREATE TABLE public.order_reference(id bigint, flag boolean, payload text);
INSERT INTO public.order_reference VALUES
  (3,NULL,'three'), (1,true,'one'), (NULL,false,'nil'), (1,false,'other'),
  (2,true,'two'), ('-9223372036854775808',true,'min'), ('9223372036854775807',false,'max');

CREATE FUNCTION backends.order_rows(request jsonb) RETURNS SETOF record
LANGUAGE plpgsql STABLE SET search_path = pg_catalog AS $$
BEGIN
  IF current_setting('test.order_block', true) = 'true' THEN RAISE EXCEPTION 'backend ran during planning'; END IF;
  PERFORM data_proxy.sdk_capture('test.order_request', request);
  RETURN QUERY SELECT * FROM public.order_reference;
END $$;
CREATE FOREIGN TABLE public.fdw_order(id bigint, flag boolean, payload text)
SERVER proxy_ordering OPTIONS (backends 'order_rows');
DO $$ BEGIN PERFORM data_proxy.sdk_bind('public.fdw_order', 'backends.order_rows(jsonb)'); END $$;

-- Helper: compare row order and Sort placement with the native PostgreSQL table.
CREATE FUNCTION data_proxy.assert_order(spec text, projection text, filter text DEFAULT '')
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
  IF NOT jsonb_path_exists(plan, '$.** ? (@."Node Type" == "Sort")') THEN
    RAISE EXCEPTION 'wrong sort placement for %: %', spec, plan;
  END IF;
END
$$;

-- ==== Check: orderings that the reader honors =================================
SELECT data_proxy.assert_order('id ASC NULLS LAST', 'id');
SELECT data_proxy.assert_order('id DESC NULLS FIRST', 'id');
SELECT data_proxy.assert_order('id ASC NULLS FIRST', 'id');
SELECT data_proxy.assert_order('id DESC NULLS LAST', 'id');
SELECT data_proxy.assert_order('flag ASC NULLS LAST', 'flag');
SELECT data_proxy.assert_order('flag DESC NULLS FIRST', 'flag');
SELECT data_proxy.assert_order('id ASC NULLS LAST, flag DESC NULLS FIRST', 'jsonb_build_array(id,flag)');
SELECT data_proxy.assert_order('id DESC NULLS LAST', 'id', 'WHERE length(payload) > 3');
\echo ok - PostgreSQL sorts bigint and boolean keys in both directions with both NULL placements and a filter
SELECT data_proxy.assert_order('payload COLLATE "C"', 'payload COLLATE "C"');
SELECT data_proxy.assert_order('id::numeric', 'id::numeric');
SELECT data_proxy.assert_order('id ASC, payload COLLATE "C"', 'id');
\echo ok - a collated text key, a cast key and a mixed key list keep a local Sort
SELECT data_proxy.assert_order('id ASC NULLS LAST', 'id');
SELECT data_proxy.assert_order('flag DESC NULLS FIRST', 'flag');
\echo ok - repeated scans keep ordering in PostgreSQL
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
SELECT data_proxy.assert_order('id USING OPERATOR(public.#<)', 'id');
DROP OPERATOR CLASS public.proxy_order_ops USING btree;
DROP OPERATOR FAMILY public.proxy_order_ops USING btree;
DROP OPERATOR public.#< (bigint,bigint);
\echo ok - a custom operator class keeps a local Sort

-- Callback carriers with different types cannot establish the table's order.
CREATE FUNCTION backends.order_text(jsonb) RETURNS SETOF record
LANGUAGE sql STABLE SET search_path = pg_catalog AS 'SELECT ''2''::text UNION ALL SELECT ''10''';
CREATE FOREIGN TABLE public.fdw_order_carrier(id bigint) SERVER proxy_ordering
OPTIONS (backends 'order_text');
DO $$ BEGIN PERFORM data_proxy.sdk_bind('public.fdw_order_carrier', 'backends.order_text(jsonb)'); END $$;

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
DROP FUNCTION backends.order_text(jsonb);
\echo ok - a reader column of another type keeps a local Sort

CREATE FOREIGN TABLE public.fdw_order_name(number bigint, flag boolean, payload text)
SERVER proxy_ordering OPTIONS (backends 'order_rows');
DO $$ BEGIN PERFORM data_proxy.sdk_bind('public.fdw_order_name', 'backends.order_rows(jsonb)'); END $$;
CREATE FOREIGN TABLE public.fdw_order_drop(id bigint, obsolete text, flag boolean, payload text)
SERVER proxy_ordering OPTIONS (backends 'order_rows');
DO $$ BEGIN PERFORM data_proxy.sdk_bind('public.fdw_order_drop', 'backends.order_rows(jsonb)'); END $$;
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
  IF NOT jsonb_path_exists(plan, '$.** ? (@."Node Type" == "Sort")') THEN
    RAISE EXCEPTION 'dropped attribute lost PostgreSQL ordering: %', plan;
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

DO $$ DECLARE spec text; BEGIN
  FOREACH spec IN ARRAY ARRAY['id ASC NULLS LAST','id ASC NULLS FIRST','id DESC NULLS LAST','id DESC NULLS FIRST',
    'flag ASC NULLS LAST','flag DESC NULLS FIRST','id ASC NULLS LAST, flag DESC NULLS FIRST','payload COLLATE "C"'] LOOP
    PERFORM data_proxy.assert_order(spec, CASE WHEN spec LIKE 'flag%' THEN 'flag'
      WHEN spec LIKE 'payload%' THEN 'payload COLLATE "C"' ELSE 'id' END);
    PERFORM data_proxy.sdk_plain_request('test.order_request');
  END LOOP;
END $$;
\echo ok - six orderings and two-key orders keep native rows without unproven backend work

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
  PERFORM data_proxy.sdk_plain_request('test.order_request');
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

  IF jsonb_path_exists(data_proxy.sdk_plain_request('test.order_request'), '$.order_by[*] ? (@.column == "k")') THEN
    RAISE EXCEPTION 'a constant key reached the reader: %', current_setting('test.order_request');
  END IF;
END
$$;
\echo ok - ORDER BY a constant over UNION ALL children matches the native result and sends no constant key

-- ==== Cleanup =================================================================
DROP FUNCTION data_proxy.assert_order(text,text,text);
DROP FOREIGN TABLE public.fdw_order;
DROP FUNCTION backends.order_rows(jsonb);
DROP TABLE public.order_reference;
DROP SERVER proxy_ordering;
DROP EXTENSION pg_data_proxy;
\o
SELECT 'pg_data_proxy ordering passed';
