\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages = warning;
CREATE EXTENSION pg_data_proxy;
CREATE SERVER proxy_ordering FOREIGN DATA WRAPPER pg_data_proxy;
CREATE TABLE public.order_reference(id bigint, flag boolean, payload text);
INSERT INTO public.order_reference VALUES
  (3,NULL,'three'), (1,true,'one'), (NULL,false,'nil'), (1,false,'other'),
  (2,true,'two'), ('-9223372036854775808',true,'min'), ('9223372036854775807',false,'max');

-- Honor trusted ordering requests while returning every row for local rechecks.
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

-- Compare row order and execution placement with the native PostgreSQL relation.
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
SELECT data_proxy.assert_order('id ASC NULLS LAST', 'id', true);
SELECT data_proxy.assert_order('id DESC NULLS FIRST', 'id', true);
SELECT data_proxy.assert_order('id ASC NULLS FIRST', 'id', true);
SELECT data_proxy.assert_order('id DESC NULLS LAST', 'id', true);
SELECT data_proxy.assert_order('flag ASC NULLS LAST', 'flag', true);
SELECT data_proxy.assert_order('flag DESC NULLS FIRST', 'flag', true);
SELECT data_proxy.assert_order('id ASC NULLS LAST, flag DESC NULLS FIRST', 'jsonb_build_array(id,flag)', true);
SELECT data_proxy.assert_order('id DESC NULLS LAST', 'id', true, 'WHERE length(payload) > 3');
SELECT data_proxy.assert_order('payload COLLATE "C"', 'payload COLLATE "C"', false);
SELECT data_proxy.assert_order('id::numeric', 'id::numeric', false);
SELECT data_proxy.assert_order('id ASC, payload COLLATE "C"', 'id', false);
ALTER FOREIGN TABLE public.fdw_order OPTIONS (SET ordering 'false');
SELECT data_proxy.assert_order('id ASC NULLS LAST', 'id', false);
ALTER FOREIGN TABLE public.fdw_order OPTIONS (DROP ordering);
SELECT data_proxy.assert_order('flag DESC NULLS FIRST', 'flag', false);
ALTER FOREIGN TABLE public.fdw_order OPTIONS (ADD ordering 'true');
SET test.order_block = 'true';
EXPLAIN (FORMAT JSON) SELECT id FROM public.fdw_order ORDER BY id;
RESET test.order_block;

-- Nonstandard operator families must keep their sort in PostgreSQL.
CREATE OPERATOR public.#< (LEFTARG=bigint, RIGHTARG=bigint, FUNCTION=pg_catalog.int8lt);
CREATE OPERATOR CLASS public.proxy_order_ops FOR TYPE bigint USING btree AS
  OPERATOR 1 public.#<, OPERATOR 3 pg_catalog.=, OPERATOR 5 pg_catalog.>,
  FUNCTION 1 pg_catalog.btint8cmp(bigint,bigint);
SELECT data_proxy.assert_order('id USING OPERATOR(public.#<)', 'id', false);
DROP OPERATOR CLASS public.proxy_order_ops USING btree;
DROP OPERATOR FAMILY public.proxy_order_ops USING btree;
DROP OPERATOR public.#< (bigint,bigint);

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
DROP FOREIGN TABLE public.fdw_order_name, public.fdw_order_drop;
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
RESET enable_material;
DROP FUNCTION data_proxy.assert_order(text,text,boolean,text);
DROP FOREIGN TABLE public.fdw_order;
DROP FUNCTION data_proxy.order_rows(jsonb);
DROP TABLE public.order_reference;
DROP SERVER proxy_ordering;
DROP EXTENSION pg_data_proxy;
\o
SELECT 'pg_data_proxy ordering passed';
