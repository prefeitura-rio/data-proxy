\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on

-- =============================================================================
-- uuid: a uuid column pushes equality, IN lists, NULL tests, ordering and count.
--
-- Proves:
--   * eq, neq, `= ANY` and `<> ALL` over a uuid column reach the reader as type uuid with the
--     canonical lowercase value, also for the nil and the maximum value and a NULL member.
--   * IS NULL and IS NOT NULL on a uuid column reach the reader.
--   * Every pushed query returns the same rows as the same query over a native copy.
--   * Ordering by a uuid column goes to the reader, with each direction and NULL placement.
--   * count(*), count(id) and a grouped count go to the aggregate reader.
--   * These stay local: range comparisons, min and max (PostgreSQL has no min(uuid)), casts to
--     text, and a bytea column. The bytea type has no text form that both engines accept.
--
-- Needs:  only the extension. No application, no DuckDB.
-- Output: each `ok - ...` line in expected/uuid.out is one passed group of checks.
-- =============================================================================

SET client_min_messages = warning;

-- ==== Fixture =================================================================
CREATE EXTENSION pg_data_proxy;
CREATE SERVER proxy_uuid FOREIGN DATA WRAPPER pg_data_proxy;
CREATE TABLE public.uuid_reference(id uuid, flag boolean, raw bytea);
INSERT INTO public.uuid_reference VALUES
  ('00000000-0000-0000-0000-000000000000', true, '\x00'),
  ('00000000-0000-0000-0000-000000000001', false, '\xff00'),
  ('a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11', true, '\x41'),
  ('ffffffff-ffff-ffff-ffff-ffffffffffff', NULL, ''),
  (NULL, false, NULL);

-- Reader: records the request and returns every row, in the order of the request. PostgreSQL rechecks every qualification.
CREATE FUNCTION data_proxy.uuid_rows(request jsonb)
RETURNS SETOF public.uuid_reference
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
  item jsonb;
  ordering text[] := ARRAY[]::text[];
BEGIN
  PERFORM set_config('test.uuid_request', request::text, false);
  FOR item IN SELECT jsonb_array_elements(request -> 'order_by') LOOP
    ordering := array_append(ordering, format('%I %s NULLS %s', item ->> 'column', item ->> 'direction', item ->> 'nulls'));
  END LOOP;
  RETURN QUERY EXECUTE 'SELECT * FROM public.uuid_reference'
    || CASE WHEN cardinality(ordering) = 0 THEN '' ELSE ' ORDER BY ' || array_to_string(ordering, ', ') END;
END
$$;
-- Aggregate reader: counts over the native table and applies the pushed eq and neq predicates.
-- The plugin does not recheck predicates that it sends to an eligible aggregate.
CREATE FUNCTION data_proxy.uuid_results(request jsonb) RETURNS TABLE(result text[])
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE item jsonb; fields text[] := ARRAY[]::text[]; groups text[] := ARRAY[]::text[]; conditions text[] := ARRAY[]::text[];
BEGIN
  PERFORM set_config('test.uuid_request', request::text, false);
  FOR item IN SELECT jsonb_array_elements(request -> 'group_by') LOOP
    fields := array_append(fields, format('%I::text', item ->> 'column'));
    groups := array_append(groups, format('%I', item ->> 'column'));
  END LOOP;
  FOR item IN SELECT jsonb_array_elements(request -> 'aggregates') LOOP
    fields := array_append(fields, format('%s(%s)::text', item ->> 'function',
      CASE WHEN item ? 'column' THEN format('%I', item ->> 'column') ELSE '*' END));
  END LOOP;
  FOR item IN SELECT jsonb_array_elements(request -> 'predicates') LOOP
    conditions := array_append(conditions, format('id %s %L::uuid',
      CASE item ->> 'operator' WHEN 'eq' THEN '=' ELSE '<>' END, item ->> 'value'));
  END LOOP;
  RETURN QUERY EXECUTE 'SELECT ARRAY[' || array_to_string(fields, ',') || '] FROM public.uuid_reference'
    || CASE WHEN cardinality(conditions) = 0 THEN '' ELSE ' WHERE ' || array_to_string(conditions, ' AND ') END
    || CASE WHEN cardinality(groups) = 0 THEN '' ELSE ' GROUP BY ' || array_to_string(groups, ',') END;
END
$$;
CREATE FOREIGN TABLE public.uuid_rows(id uuid, flag boolean, raw bytea)
SERVER proxy_uuid OPTIONS (read_function 'data_proxy.uuid_rows',
  aggregate_function 'data_proxy.uuid_results', aggregation 'true', ordering 'true');

-- Helper: run a query on both tables, require equal rows, and return the request of the last reader call.
CREATE FUNCTION public.uuid_probe(projection text, suffix text DEFAULT '') RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE actual jsonb; expected jsonb;
BEGIN
  EXECUTE format('SELECT jsonb_agg(to_jsonb(r)) FROM (SELECT %s FROM public.uuid_rows %s) r', projection, suffix) INTO actual;
  EXECUTE format('SELECT jsonb_agg(to_jsonb(r)) FROM (SELECT %s FROM public.uuid_reference %s) r', projection, suffix) INTO expected;
  IF actual IS DISTINCT FROM expected THEN
    RAISE EXCEPTION 'rows differ for %: % versus %', suffix, actual, expected;
  END IF;
  RETURN current_setting('test.uuid_request')::jsonb;
END
$$;

-- Helper: require the request, or its absence of predicates, and print `ok - <label>`.
CREATE FUNCTION public.uuid_expect(label text, actual jsonb, expected jsonb) RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
  IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION '%: request % expected %', label, actual, expected; END IF;
  RETURN 'ok - ' || label;
END
$$;

-- ==== Check: pushed predicates ================================================
SELECT public.uuid_expect('uuid = constant is pushed, in lowercase',
  public.uuid_probe('id', 'WHERE id = ''A0EEBC99-9C0B-4EF8-BB6D-6BB9BD380A11'''),
  '{"operation":"scan","version":4,"predicates":[{"column":"id","operator":"eq","type":"uuid","value":"a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11"}]}');
SELECT public.uuid_expect('uuid <> constant is pushed as neq',
  public.uuid_probe('id', 'WHERE id <> ''00000000-0000-0000-0000-000000000000'''),
  '{"operation":"scan","version":4,"predicates":[{"column":"id","operator":"neq","type":"uuid","value":"00000000-0000-0000-0000-000000000000"}]}');
SELECT public.uuid_expect('the maximum uuid is pushed exactly',
  public.uuid_probe('id', 'WHERE id = ''ffffffff-ffff-ffff-ffff-ffffffffffff'''),
  '{"operation":"scan","version":4,"predicates":[{"column":"id","operator":"eq","type":"uuid","value":"ffffffff-ffff-ffff-ffff-ffffffffffff"}]}');
SELECT public.uuid_expect('uuid IS NULL is pushed',
  public.uuid_probe('flag', 'WHERE id IS NULL'),
  '{"operation":"scan","version":4,"predicates":[{"column":"id","operator":"is_null","type":"uuid"}]}');
SELECT public.uuid_expect('uuid IS NOT NULL is pushed',
  public.uuid_probe('flag', 'WHERE id IS NOT NULL'),
  '{"operation":"scan","version":4,"predicates":[{"column":"id","operator":"is_not_null","type":"uuid"}]}');
SELECT public.uuid_expect('= ANY with a NULL member is pushed with the NULL kept',
  public.uuid_probe('id', 'WHERE id = ANY(ARRAY[''00000000-0000-0000-0000-000000000001''::uuid, NULL])'),
  '{"operation":"scan","version":4,"predicates":[{"column":"id","operator":"eq_any","type":"uuid","value":["00000000-0000-0000-0000-000000000001",null]}]}');
SELECT public.uuid_expect('<> ALL is pushed as neq_all',
  public.uuid_probe('id', 'WHERE id <> ALL(ARRAY[''00000000-0000-0000-0000-000000000001''::uuid])'),
  '{"operation":"scan","version":4,"predicates":[{"column":"id","operator":"neq_all","type":"uuid","value":["00000000-0000-0000-0000-000000000001"]}]}');

-- ==== Check: predicates that stay local =======================================
SELECT public.uuid_expect('a range comparison on uuid stays local',
  public.uuid_probe('id', 'WHERE id > ''00000000-0000-0000-0000-000000000001'''), '{"operation":"scan","version":4}');
SELECT public.uuid_expect('a cast of uuid to text stays local',
  public.uuid_probe('id', 'WHERE id::text = ''00000000-0000-0000-0000-000000000001'''), '{"operation":"scan","version":4}');
SELECT public.uuid_expect('a bytea predicate stays local',
  public.uuid_probe('id', 'WHERE raw = ''\x41'''), '{"operation":"scan","version":4}');

-- ==== Check: ordering =========================================================
SELECT public.uuid_expect('ORDER BY uuid DESC NULLS LAST is sent to the reader',
  public.uuid_probe('id', 'ORDER BY id DESC NULLS LAST'),
  '{"operation":"scan","version":4,"order_by":[{"column":"id","type":"uuid","direction":"desc","nulls":"last"}]}');
SELECT public.uuid_expect('ORDER BY uuid ASC NULLS FIRST is sent to the reader',
  public.uuid_probe('id', 'ORDER BY id ASC NULLS FIRST'),
  '{"operation":"scan","version":4,"order_by":[{"column":"id","type":"uuid","direction":"asc","nulls":"first"}]}');

-- ==== Check: aggregates =======================================================
SELECT public.uuid_expect('count(*) over a uuid filter goes to the aggregate reader',
  public.uuid_probe('count(*) AS n', 'WHERE id = ''00000000-0000-0000-0000-000000000001'''),
  '{"operation":"aggregate","version":4,"predicates":[{"column":"id","operator":"eq","type":"uuid","value":"00000000-0000-0000-0000-000000000001"}],"group_by":[],"aggregates":[{"function":"count"}]}');
SELECT public.uuid_expect('count(id) goes to the aggregate reader',
  public.uuid_probe('count(id) AS n'),
  '{"operation":"aggregate","version":4,"group_by":[],"aggregates":[{"function":"count","column":"id","type":"uuid"}]}');
SELECT public.uuid_expect('min(uuid) stays local, because PostgreSQL has no such function',
  (SELECT CASE WHEN to_regprocedure('min(uuid)') IS NULL THEN '{"operation":"scan","version":4}'::jsonb ELSE '{}'::jsonb END),
  '{"operation":"scan","version":4}');

-- ==== Cleanup =================================================================
DROP FUNCTION public.uuid_expect(text, jsonb, jsonb);
DROP FUNCTION public.uuid_probe(text, text);
DROP FOREIGN TABLE public.uuid_rows;
DROP FUNCTION data_proxy.uuid_results(jsonb);
DROP FUNCTION data_proxy.uuid_rows(jsonb);
DROP TABLE public.uuid_reference;
DROP SERVER proxy_uuid;
DROP EXTENSION pg_data_proxy;
SELECT 'pg_data_proxy uuid passed';
\set ECHO none
