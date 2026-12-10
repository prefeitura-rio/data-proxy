\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on

-- =============================================================================
-- text and numeric: a text column and a numeric(p<=18) column push the comparisons that DuckDB answers like PostgreSQL.
--
-- Proves:
--   * Equality, IN, NOT IN and NULL tests on text push under the default collation and under C. The value keeps its
--     trailing space, its quote, its backslash and its Unicode form.
--   * Range comparisons and ORDER BY on text push only under the C collation. The default collation stays local.
--   * A nondeterministic collation, a char(n) column and a text of 256 bytes or more stay local. A text parameter of
--     256 bytes or more raises an error. A text of 255 bytes pushes.
--   * numeric(p<=18) pushes comparisons and ordering, and its aggregates stay local, except count.
--   * A numeric of more than 18 digits and a NaN stay local.
--   * Every pushed query returns the same rows as the same query over a native copy.
--
-- Needs:  only the extension and ICU. No application, no DuckDB.
-- Output: each `ok - ...` line in expected/text.out is one passed check.
-- =============================================================================

SET client_min_messages = warning;

-- ==== Fixture =================================================================
CREATE EXTENSION pg_data_proxy;
CREATE SERVER proxy_text FOREIGN DATA WRAPPER pg_data_proxy;
CREATE COLLATION public.insensitive (provider = icu, locale = 'und-u-ks-level2', deterministic = false);
CREATE TABLE public.text_reference(id bigint, label text, label_c text COLLATE "C", ci text COLLATE public.insensitive,
  padded char(4), amount numeric(18,4), wide numeric(30,2));
INSERT INTO public.text_reference VALUES
  (1, 'a', 'a', 'a', 'a', 1.5000, 1.50),
  (2, 'a ', 'a ', 'A', 'a   ', -12.0001, 99999999999999999999.99),
  (3, '', '', 'b', '', 0.0000, 0),
  (4, 'it''s', 'it''s', 'B', 'ab', 99999999999999.9999, NULL),
  (5, 'back\slash', 'back\slash', 'c', 'abc', -99999999999999.9999, 1),
  (6, U&'\00E9', U&'\00E9', 'd', 'abcd', NULL, 2),
  (7, U&'e\0301', U&'e\0301', 'e', 'x', 'NaN', 3),
  (8, NULL, NULL, NULL, NULL, 2.5000, NULL),
  (9, repeat('x', 255), repeat('x', 255), 'f', 'y', 7.0000, 4);

CREATE FUNCTION data_proxy.text_rows(request jsonb)
RETURNS SETOF public.text_reference
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
  item jsonb;
  ordering text[] := ARRAY[]::text[];
BEGIN
  PERFORM set_config('test.text_request', request::text, false);
  FOR item IN SELECT jsonb_array_elements(request -> 'order_by') LOOP
    ordering := array_append(ordering, format('%I %s NULLS %s', item ->> 'column', item ->> 'direction', item ->> 'nulls'));
  END LOOP;
  RETURN QUERY EXECUTE 'SELECT * FROM public.text_reference'
    || CASE WHEN cardinality(ordering) = 0 THEN '' ELSE ' ORDER BY ' || array_to_string(ordering, ', ') END;
END
$$;
CREATE FUNCTION data_proxy.text_results(request jsonb) RETURNS TABLE(result text[])
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE item jsonb; fields text[] := ARRAY[]::text[]; groups text[] := ARRAY[]::text[];
BEGIN
  PERFORM set_config('test.text_request', request::text, false);
  FOR item IN SELECT jsonb_array_elements(request -> 'group_by') LOOP
    fields := array_append(fields, format('%I::text', item ->> 'column'));
    groups := array_append(groups, format('%I', item ->> 'column'));
  END LOOP;
  FOR item IN SELECT jsonb_array_elements(request -> 'aggregates') LOOP
    fields := array_append(fields, format('%s(%s)::text', item ->> 'function',
      CASE WHEN item ? 'column' THEN format('%I', item ->> 'column') ELSE '*' END));
  END LOOP;
  RETURN QUERY EXECUTE 'SELECT ARRAY[' || array_to_string(fields, ',') || '] FROM public.text_reference'
    || CASE WHEN cardinality(groups) = 0 THEN '' ELSE ' GROUP BY ' || array_to_string(groups, ',') END;
END
$$;
CREATE FOREIGN TABLE public.text_rows(id bigint, label text, label_c text COLLATE "C", ci text COLLATE public.insensitive,
  padded char(4), amount numeric(18,4), wide numeric(30,2))
SERVER proxy_text OPTIONS (read_function 'data_proxy.text_rows',
  aggregate_function 'data_proxy.text_results', aggregation 'true', ordering 'true');

CREATE FUNCTION public.text_probe(projection text, suffix text DEFAULT '') RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE actual jsonb; expected jsonb;
BEGIN
  PERFORM set_config('test.text_request', '{}', false);
  EXECUTE format('SELECT jsonb_agg(to_jsonb(r)) FROM (SELECT %s FROM public.text_rows %s) r', projection, suffix) INTO actual;
  EXECUTE format('SELECT jsonb_agg(to_jsonb(r)) FROM (SELECT %s FROM public.text_reference %s) r', projection, suffix) INTO expected;
  IF actual IS DISTINCT FROM expected THEN
    RAISE EXCEPTION 'rows differ for %: % versus %', suffix, actual, expected;
  END IF;
  RETURN current_setting('test.text_request')::jsonb;
END
$$;

-- Helper: require the first predicate of the request, or its absence, and print `ok - <label>`.
CREATE FUNCTION public.text_expect(label text, actual jsonb, expected jsonb) RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
  IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION '%: request % expected %', label, actual, expected; END IF;
  RETURN 'ok - ' || label;
END
$$;

-- ==== Check: pushed text ======================================================
SELECT public.text_expect('text = constant keeps the trailing space',
  public.text_probe('id', 'WHERE label = ''a '''),
  '{"operation":"scan","version":3,"predicates":[{"column":"label","operator":"eq","type":"text","value":"a "}]}');
SELECT public.text_expect('text <> constant is pushed',
  public.text_probe('id', 'WHERE label <> ''a'''),
  '{"operation":"scan","version":3,"predicates":[{"column":"label","operator":"neq","type":"text","value":"a"}]}');
SELECT public.text_expect('the empty string is pushed',
  public.text_probe('id', 'WHERE label = '''''),
  '{"operation":"scan","version":3,"predicates":[{"column":"label","operator":"eq","type":"text","value":""}]}');
SELECT public.text_expect('a quote is pushed as sent',
  public.text_probe('id', 'WHERE label = ''it''''s'''),
  '{"operation":"scan","version":3,"predicates":[{"column":"label","operator":"eq","type":"text","value":"it''s"}]}');
SELECT public.text_expect('a backslash is escaped in the JSON',
  public.text_probe('id', 'WHERE label = ''back\slash'''),
  '{"operation":"scan","version":3,"predicates":[{"column":"label","operator":"eq","type":"text","value":"back\\slash"}]}');
SELECT public.text_expect('a composed accent is pushed as sent',
  public.text_probe('id', 'WHERE label = U&''\00E9'''),
  '{"operation":"scan","version":3,"predicates":[{"column":"label","operator":"eq","type":"text","value":"é"}]}');
SELECT public.text_expect('a decomposed accent is a different value',
  public.text_probe('id', 'WHERE label = U&''e\0301'''),
  jsonb_build_object('operation', 'scan', 'version', 3, 'predicates', jsonb_build_array(
    jsonb_build_object('column', 'label', 'operator', 'eq', 'type', 'text', 'value', U&'e\0301'::text))));
SELECT public.text_expect('IN with a NULL member is pushed with the NULL kept',
  public.text_probe('id', 'WHERE label = ANY(ARRAY[''a'', NULL])'),
  '{"operation":"scan","version":3,"predicates":[{"column":"label","operator":"eq_any","type":"text","value":["a",null]}]}');
SELECT public.text_expect('NOT IN is pushed as neq_all',
  public.text_probe('id', 'WHERE label <> ALL(ARRAY[''a'', ''b''])'),
  '{"operation":"scan","version":3,"predicates":[{"column":"label","operator":"neq_all","type":"text","value":["a","b"]}]}');
SELECT public.text_expect('text IS NULL is pushed',
  public.text_probe('id', 'WHERE label IS NULL'),
  '{"operation":"scan","version":3,"predicates":[{"column":"label","operator":"is_null","type":"text"}]}');
SELECT public.text_expect('a text of 255 bytes is pushed',
  to_jsonb(length(public.text_probe('id', 'WHERE label = repeat(''x'', 255)') #>> '{predicates,0,value}')),
  '255'::jsonb);
SELECT public.text_expect('a text of 256 bytes stays local',
  public.text_probe('id', 'WHERE label = repeat(''x'', 256)'), '{"operation":"scan","version":3}');
SELECT public.text_expect('a text array with one long member stays local',
  public.text_probe('id', 'WHERE label = ANY(ARRAY[''a'', repeat(''x'', 256)])'), '{"operation":"scan","version":3}');

-- ==== Check: collation ========================================================
SELECT public.text_expect('a range comparison under the default collation stays local',
  public.text_probe('id', 'WHERE label > ''a'''), '{"operation":"scan","version":3}');
SELECT public.text_expect('a range comparison under C is pushed',
  public.text_probe('id', 'WHERE label_c >= ''a'''),
  '{"operation":"scan","version":3,"predicates":[{"column":"label_c","operator":"gte","type":"text","value":"a"}]}');
SELECT public.text_expect('equality under C is pushed',
  public.text_probe('id', 'WHERE label_c = ''a'''),
  '{"operation":"scan","version":3,"predicates":[{"column":"label_c","operator":"eq","type":"text","value":"a"}]}');
SELECT public.text_expect('a COLLATE clause on a column keeps the comparison local',
  public.text_probe('id', 'WHERE label COLLATE "C" < ''b'''), '{"operation":"scan","version":3}');
SELECT public.text_expect('equality under a nondeterministic collation stays local',
  public.text_probe('id', 'WHERE ci = ''a'''), '{"operation":"scan","version":3}');
SELECT public.text_expect('a char(4) comparison stays local',
  public.text_probe('id', 'WHERE padded = ''a'''), '{"operation":"scan","version":3}');

-- ==== Check: ordering and aggregates ==========================================
SELECT public.text_expect('ORDER BY text under the default collation stays local',
  public.text_probe('id', 'ORDER BY label'), '{"operation":"scan","version":3}');
SELECT public.text_expect('ORDER BY text under C is sent to the reader',
  public.text_probe('id', 'ORDER BY label_c DESC NULLS LAST'),
  '{"operation":"scan","version":3,"order_by":[{"column":"label_c","type":"text","direction":"desc","nulls":"last"}]}');
SELECT public.text_expect('count(label) goes to the aggregate reader',
  public.text_probe('count(label) AS n'),
  '{"operation":"aggregate","version":3,"group_by":[],"aggregates":[{"function":"count","column":"label","type":"text"}]}');
SELECT public.text_expect('min(text) under C goes to the aggregate reader',
  public.text_probe('min(label_c) AS n'),
  '{"operation":"aggregate","version":3,"group_by":[],"aggregates":[{"function":"min","column":"label_c","type":"text"}]}');
SELECT public.text_expect('max(text) under C goes to the aggregate reader',
  public.text_probe('max(label_c) AS n'),
  '{"operation":"aggregate","version":3,"group_by":[],"aggregates":[{"function":"max","column":"label_c","type":"text"}]}');
-- PostgreSQL plans min(x) as an ordered scan with a NULL test when the aggregate stays local.
SELECT public.text_expect('min(text) under the default collation stays local',
  to_jsonb(public.text_probe('min(label) AS n') ->> 'operation'), '"scan"'::jsonb);
SELECT public.text_expect('a text grouping key goes to the aggregate reader',
  public.text_probe('label, count(*) AS n', 'GROUP BY label'),
  '{"operation":"aggregate","version":3,"group_by":[{"column":"label","type":"text"}],"aggregates":[{"function":"count"}]}');

-- ==== Check: numeric ==========================================================
SELECT public.text_expect('numeric = constant is pushed in plain decimal text',
  public.text_probe('id', 'WHERE amount = 1.5'),
  '{"operation":"scan","version":3,"predicates":[{"column":"amount","operator":"eq","type":"numeric","value":"1.5"}]}');
SELECT public.text_expect('a negative numeric of 18 digits is pushed',
  public.text_probe('id', 'WHERE amount < -99999999999999.9999'),
  '{"operation":"scan","version":3,"predicates":[{"column":"amount","operator":"lt","type":"numeric","value":"-99999999999999.9999"}]}');
SELECT public.text_expect('numeric IN is pushed',
  public.text_probe('id', 'WHERE amount = ANY(ARRAY[0.0000, 2.5])'),
  '{"operation":"scan","version":3,"predicates":[{"column":"amount","operator":"eq_any","type":"numeric","value":["0.0000","2.5"]}]}');
SELECT public.text_expect('numeric IS NULL is pushed',
  public.text_probe('id', 'WHERE amount IS NULL'),
  '{"operation":"scan","version":3,"predicates":[{"column":"amount","operator":"is_null","type":"numeric"}]}');
SELECT public.text_expect('a numeric constant of 19 digits stays local',
  public.text_probe('id', 'WHERE amount = 1234567890123456789'), '{"operation":"scan","version":3}');
SELECT public.text_expect('a NaN constant stays local',
  public.text_probe('id', 'WHERE amount = ''NaN'''), '{"operation":"scan","version":3}');
SELECT public.text_expect('a numeric(30,2) column stays local',
  public.text_probe('id', 'WHERE wide = 1.5'), '{"operation":"scan","version":3}');
SELECT public.text_expect('ORDER BY numeric is sent to the reader',
  public.text_probe('id', 'ORDER BY amount ASC NULLS FIRST'),
  '{"operation":"scan","version":3,"order_by":[{"column":"amount","type":"numeric","direction":"asc","nulls":"first"}]}');
SELECT public.text_expect('sum(numeric) goes to the aggregate reader',
  public.text_probe('sum(amount) AS n'),
  '{"operation":"aggregate","version":3,"group_by":[],"aggregates":[{"function":"sum","column":"amount","type":"numeric"}]}');
SELECT public.text_expect('min(numeric) goes to the aggregate reader',
  public.text_probe('min(amount) AS n'),
  '{"operation":"aggregate","version":3,"group_by":[],"aggregates":[{"function":"min","column":"amount","type":"numeric"}]}');
SELECT public.text_expect('a numeric grouping key goes to the aggregate reader',
  public.text_probe('amount, count(*) AS n', 'GROUP BY amount'),
  '{"operation":"aggregate","version":3,"group_by":[{"column":"amount","type":"numeric"}],"aggregates":[{"function":"count"}]}');
SELECT public.text_expect('sum(numeric(30,2)) stays local',
  to_jsonb(public.text_probe('sum(wide) AS n') ->> 'operation'), '"scan"'::jsonb);
SELECT public.text_expect('count(amount) goes to the aggregate reader',
  public.text_probe('count(amount) AS n'),
  '{"operation":"aggregate","version":3,"group_by":[],"aggregates":[{"function":"count","column":"amount","type":"numeric"}]}');

-- ==== Check: a parameter that does not fit ====================================
PREPARE long_text(text) AS SELECT id FROM public.text_rows WHERE label = $1;
SET plan_cache_mode = force_generic_plan;
DO $$
BEGIN
  BEGIN
    EXECUTE 'EXECUTE long_text(' || quote_literal(repeat('x', 256)) || ')';
    RAISE EXCEPTION 'a text parameter of 256 bytes was accepted';
  EXCEPTION WHEN string_data_right_truncation THEN
    NULL;
  END;
END
$$;
SELECT 'ok - a text parameter of 256 bytes raises an error';
EXECUTE long_text('a ');
RESET plan_cache_mode;
DEALLOCATE long_text;

-- ==== Cleanup =================================================================
DROP FUNCTION public.text_expect(text, jsonb, jsonb);
DROP FUNCTION public.text_probe(text, text);
DROP FOREIGN TABLE public.text_rows;
DROP FUNCTION data_proxy.text_results(jsonb);
DROP FUNCTION data_proxy.text_rows(jsonb);
DROP TABLE public.text_reference;
DROP COLLATION public.insensitive;
DROP SERVER proxy_text;
DROP EXTENSION pg_data_proxy;
SELECT 'pg_data_proxy text passed';
\set ECHO none
