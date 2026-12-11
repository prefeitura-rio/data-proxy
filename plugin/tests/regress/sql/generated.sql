\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on

-- =============================================================================
-- generated: bounded, fixed-seed queries and option values against the foreign table.
--
-- Proves:
--   * 300 generated queries over a foreign table return the same rows, or the same
--     SQLSTATE, as the same query over a native copy of the rows. The queries mix
--     predicates (comparisons, NULL tests, arrays with NULL, NOT, OR), orderings and
--     aggregates with and without GROUP BY. Values include the int64 limits and NULL.
--   * 300 generated predicate trees of AND, OR, NOT, IS DISTINCT FROM and four column types, up to four levels deep,
--     return the same rows as the native table.
--   * 300 generated pages (an order, a qualification, LIMIT and OFFSET over rows with ties and NULLs) return the native page.
--   * An array of 20003 members and a 200-level NOT nesting keep the native result.
--   * 200 generated option strings for `rows` either work or raise 22023.
--
-- Reach: this is a differential run on generated SQL. It is not coverage-guided
-- fuzzing. It finds a crash, a wrong result or a stray SQLSTATE for those shapes only.
-- The same seed always builds the same queries. Print the seed with `\echo` and rerun
-- with `--set=seed=<n>` to reproduce a failure.
--
-- Failing seeds: add one `-- seed <n>: <defect>` line and keep the seed as a case below.
--
-- Needs:  only the extension. No application, no DuckDB.
-- Output: each `ok - ...` line in expected/generated.out is one passed group of checks.
-- =============================================================================

\if :{?seed}
\else
  \set seed 20260101
\endif

SET client_min_messages = warning;

-- ==== Fixture =================================================================

CREATE EXTENSION pg_data_proxy;
CREATE SERVER proxy_generated FOREIGN DATA WRAPPER pg_data_proxy;

-- Native rows: NULL keys, duplicates, both int64 limits and every flag value.
CREATE TABLE public.gen_reference(id bigint, flag boolean, name text);
INSERT INTO public.gen_reference VALUES
  (1, true, 'a'), (2, false, 'b'), (3, NULL, 'c'), (NULL, true, 'n'), (NULL, NULL, NULL),
  (1, true, 'dup'), (0, false, ''), (-1, true, 'neg'),
  ('-9223372036854775808', false, 'min'), ('9223372036854775807', NULL, 'max'),
  ('9223372036854775807', true, 'max2'), (42, false, 'x');

-- Scan reader: honors the ordering request and returns every row for local rechecks.
CREATE FUNCTION data_proxy.gen_rows(request jsonb)
RETURNS TABLE(id bigint, flag boolean, name text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
  item jsonb;
  ordering text[] := ARRAY[]::text[];
BEGIN
  FOR item IN SELECT jsonb_array_elements(request -> 'order_by') LOOP
    ordering := array_append(ordering, format('%I %s NULLS %s', item ->> 'column', item ->> 'direction', item ->> 'nulls'));
  END LOOP;
  RETURN QUERY EXECUTE 'SELECT * FROM public.gen_reference' ||
    CASE WHEN cardinality(ordering) = 0 THEN '' ELSE ' ORDER BY ' || array_to_string(ordering, ', ') END;
END
$$;

-- Aggregate reader: applies the pushed predicates, then computes the requested groups.
-- The plugin sends every qualification of an eligible aggregate here and rechecks nothing,
-- so the reader must apply them exactly. Operators are the wire names of the plugin.
CREATE FUNCTION data_proxy.gen_aggregates(request jsonb) RETURNS TABLE(result text[])
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
  item jsonb;
  fields text[] := ARRAY[]::text[];
  groups text[] := ARRAY[]::text[];
  conditions text[] := ARRAY['true'];
  column_ text;
  type_ text;
  value jsonb;
  members text[];
BEGIN
  FOR item IN SELECT jsonb_array_elements(coalesce(request -> 'predicates', '[]')) LOOP
    column_ := format('%I', item ->> 'column');
    type_ := item ->> 'type';
    value := item -> 'value';
    IF item ->> 'operator' IN ('eq_any', 'neq_all') THEN
      members := CASE WHEN jsonb_typeof(value) = 'null' THEN NULL
        ELSE coalesce((SELECT array_agg(m) FROM jsonb_array_elements_text(value) m), ARRAY[]::text[]) END;
      conditions := array_append(conditions, format('%s %s (%L::%s[])', column_,
        CASE item ->> 'operator' WHEN 'eq_any' THEN '= ANY' ELSE '<> ALL' END, members, type_));
    ELSIF item ->> 'operator' IN ('is_null', 'is_not_null') THEN
      conditions := array_append(conditions, format('%s IS %sNULL', column_,
        CASE item ->> 'operator' WHEN 'is_null' THEN '' ELSE 'NOT ' END));
    ELSE
      conditions := array_append(conditions, format('%s %s %s', column_,
        CASE item ->> 'operator' WHEN 'eq' THEN '=' WHEN 'neq' THEN '<>' WHEN 'lt' THEN '<'
          WHEN 'lte' THEN '<=' WHEN 'gt' THEN '>' WHEN 'gte' THEN '>=' END,
        CASE WHEN jsonb_typeof(value) = 'null' THEN 'NULL' ELSE format('%L::%s', value #>> '{}', type_) END));
    END IF;
  END LOOP;
  FOR item IN SELECT jsonb_array_elements(request -> 'group_by') LOOP
    fields := array_append(fields, format('%I::text', item ->> 'column'));
    groups := array_append(groups, format('%I', item ->> 'column'));
  END LOOP;
  FOR item IN SELECT jsonb_array_elements(request -> 'aggregates') LOOP
    fields := array_append(fields, format('%s(%s)::text', item ->> 'function',
      CASE WHEN item ? 'column' THEN format('%I', item ->> 'column') ELSE '*' END));
  END LOOP;
  RETURN QUERY EXECUTE 'SELECT ARRAY[' || array_to_string(fields, ',') || '] FROM public.gen_reference WHERE '
    || array_to_string(conditions, ' AND ')
    || CASE WHEN cardinality(groups) = 0 THEN '' ELSE ' GROUP BY ' || array_to_string(groups, ',') END;
END
$$;

CREATE FOREIGN TABLE public.fdw_gen(id bigint, flag boolean, name text)
SERVER proxy_generated OPTIONS (read_function 'data_proxy.gen_rows', ordering 'true',
  aggregate_function 'data_proxy.gen_aggregates', aggregation 'true');

-- Helper: pick one element of a list, from the seed, a case number and a slot number.
CREATE FUNCTION pg_temp.pick(items text[], seed int, n int, slot int) RETURNS text
LANGUAGE sql IMMUTABLE AS $$
  SELECT items[1 + abs(hashtext(format('%s:%s:%s', seed, n, slot))) % cardinality(items)]
$$;

-- Helper: run a query and return its rows as sorted JSON, or its SQLSTATE.
CREATE FUNCTION pg_temp.outcome(query text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE result jsonb;
BEGIN
  EXECUTE 'SELECT coalesce(jsonb_agg(to_jsonb(r) ORDER BY to_jsonb(r)::text), ''[]'') FROM (' || query || ') r' INTO result;
  RETURN result::text;
EXCEPTION WHEN OTHERS THEN
  RETURN 'SQLSTATE ' || SQLSTATE;
END
$$;

-- ==== Check: generated queries equal the native result ========================

\echo seed :seed

-- psql does not substitute variables inside a DO body, so pass the seed as a setting.
\o /dev/null
SELECT set_config('generated.seed', :'seed', false);
\o

DO $$
DECLARE
  seed int := current_setting('generated.seed')::int;
  values_ text[] := ARRAY['-9223372036854775808', '-1', '0', '1', '2', '42', '9223372036854775807', 'NULL'];
  predicates text[] := ARRAY[
    'id = %1$s', 'id <> %1$s', 'id < %1$s', 'id <= %1$s', 'id > %1$s', 'id >= %1$s',
    'id IS NULL', 'id IS NOT NULL', 'flag', 'NOT flag', 'flag IS NULL', 'flag IS NOT NULL',
    'id = ANY(ARRAY[%1$s, %2$s, NULL]::bigint[])', 'id <> ALL(ARRAY[%1$s, %2$s]::bigint[])',
    'NOT (id < %1$s)', '(id = %1$s OR flag)', 'length(name) > 1', 'id = ANY(ARRAY[]::bigint[])'];
  orders text[] := ARRAY[
    '', ' ORDER BY id', ' ORDER BY id DESC NULLS FIRST', ' ORDER BY flag, id DESC NULLS LAST',
    ' ORDER BY name COLLATE "C"', ' ORDER BY id::numeric'];
  aggregates text[] := ARRAY[
    'count(*)', 'count(id)', 'sum(id)', 'min(id)', 'max(id)', 'avg(id)', 'count(flag)', 'count(t.*)'];
  n int;
  parts text[];
  slot int;
  predicate text;
  where_clause text;
  list text;
  query text;
  native text;
  mismatches int := 0;
BEGIN
  FOR n IN 1..300 LOOP
    parts := ARRAY[]::text[];
    FOR slot IN 1..(abs(hashtext(format('%s:%s:w', seed, n))) % 4) LOOP
      predicate := pg_temp.pick(predicates, seed, n, slot);
      parts := array_append(parts, format(predicate, pg_temp.pick(values_, seed, n, 10 + slot), pg_temp.pick(values_, seed, n, 20 + slot)));
    END LOOP;
    where_clause := CASE WHEN cardinality(parts) = 0 THEN '' ELSE ' WHERE ' || array_to_string(parts, ' AND ') END;

    IF n % 2 = 0 THEN
      list := pg_temp.pick(aggregates, seed, n, 30) || ', ' || pg_temp.pick(aggregates, seed, n, 31);
      query := CASE WHEN n % 4 = 0 THEN format('SELECT flag, %s FROM %%s t%s GROUP BY flag', list, where_clause)
                    ELSE format('SELECT %s FROM %%s t%s', list, where_clause) END;
    ELSE
      query := format('SELECT * FROM %%s t%s%s', where_clause, pg_temp.pick(orders, seed, n, 40));
    END IF;

    native := pg_temp.outcome(format(query, 'public.gen_reference'));
    IF native IS DISTINCT FROM pg_temp.outcome(format(query, 'public.fdw_gen')) THEN
      mismatches := mismatches + 1;
      RAISE WARNING 'generated case % differs for seed %: %', n, seed, format(query, 'public.fdw_gen');
    END IF;
  END LOOP;
  IF mismatches > 0 THEN
    RAISE EXCEPTION '% generated queries differ from the native result (seed %)', mismatches, seed;
  END IF;
END
$$;
\echo ok - 300 generated queries match the native result or its SQLSTATE

-- ==== Check: generated predicate trees equal the native result ================
-- Each tree nests AND, OR and NOT over leaves of four column types, up to four levels, with NULLs in every column.
-- The same seed builds the same trees. A failing seed prints the tree and the two results.

CREATE TABLE public.gen_tree_reference(id bigint, flag boolean, label text, day date);
INSERT INTO public.gen_tree_reference SELECT * FROM (VALUES
  (1, true, 'a', '2024-01-01'::date), (2, false, 'b', '2024-02-29'), (3, NULL, 'c', NULL), (NULL, true, 'a', '2024-01-01'),
  (NULL, NULL, NULL, NULL), (1, NULL, 'b', '2025-03-04'), (2, true, NULL, '2024-01-01'), (3, false, 'a', NULL),
  (0, false, '', '1970-01-01'), (-1, NULL, 'it''s', '2024-02-29'),
  (4, true, 'd', '0044-03-15 BC'), (5, false, 'e', '10000-01-01')) AS v;
CREATE FUNCTION data_proxy.gen_tree_rows(request jsonb) RETURNS SETOF public.gen_tree_reference
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$ SELECT * FROM public.gen_tree_reference $$;
CREATE FOREIGN TABLE public.fdw_gen_tree(id bigint, flag boolean, label text, day date)
SERVER proxy_generated OPTIONS (read_function 'data_proxy.gen_tree_rows');

-- Helper: build one random tree as SQL text. Depth 0 is a leaf. A deeper node is AND, OR or NOT over smaller trees.
CREATE FUNCTION pg_temp.tree(seed int, n int, path text, depth int) RETURNS text
LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
  leaves text[] := ARRAY[
    'id = 1', 'id = 2', 'id <> 1', 'id < 2', 'id >= 2', 'id IS NULL', 'id IS NOT NULL', 'id IS DISTINCT FROM 1',
    'id IS NOT DISTINCT FROM NULL::bigint', 'id = ANY(ARRAY[1, NULL]::bigint[])', 'id <> ALL(ARRAY[2, 3]::bigint[])',
    'flag = true', 'flag IS NULL', 'flag IS NOT NULL', 'flag IS DISTINCT FROM false',
    'label = ''a''', 'label <> ''b''', 'label IS NULL', 'label IS DISTINCT FROM ''a''', 'label = ANY(ARRAY[''a'', NULL])',
    'label COLLATE "C" > ''a''', 'day = ''2024-01-01''::date', 'day > ''2024-02-01''::date', 'day IS NULL',
    'day IS DISTINCT FROM ''2024-01-01''::date', 'length(label) = 1', 'flag',
    'day = ''0044-03-15 BC''::date', 'day < ''0001-01-01''::date', 'day >= ''10000-01-01''::date'];
  kind int := abs(hashtext(format('%s:%s:%s:k', seed, n, path))) % 5;
BEGIN
  IF depth = 0 OR kind = 0 THEN
    RETURN leaves[1 + abs(hashtext(format('%s:%s:%s:l', seed, n, path))) % cardinality(leaves)];
  END IF;
  IF kind = 1 THEN
    RETURN format('NOT (%s)', pg_temp.tree(seed, n, path || 'n', depth - 1));
  END IF;
  RETURN format('(%s %s %s)', pg_temp.tree(seed, n, path || 'l', depth - 1), CASE WHEN kind = 2 THEN 'AND' ELSE 'OR' END,
    pg_temp.tree(seed, n, path || 'r', depth - 1));
END
$$;

DO $$
DECLARE
  seed int := current_setting('generated.seed')::int;
  n int;
  tree text;
  native text;
  actual text;
  mismatches int := 0;
BEGIN
  FOR n IN 1..300 LOOP
    tree := pg_temp.tree(seed, n, '', 4);
    native := pg_temp.outcome(format('SELECT * FROM public.gen_tree_reference WHERE %s', tree));
    actual := pg_temp.outcome(format('SELECT * FROM public.fdw_gen_tree WHERE %s', tree));
    IF native IS DISTINCT FROM actual THEN
      mismatches := mismatches + 1;
      RAISE WARNING 'generated tree % differs for seed %: %', n, seed, tree;
    END IF;
  END LOOP;
  IF mismatches > 0 THEN
    RAISE EXCEPTION '% generated trees differ from the native result (seed %)', mismatches, seed;
  END IF;
END
$$;
\echo ok - 300 generated predicate trees match the native result

-- ==== Check: generated pages equal the native result ==========================
-- Each case picks an order that ends with the unique id (or one that does not), a qualification (exact or local), a LIMIT and an
-- OFFSET. The foreign table must return the native page. The same seed builds the same cases.
CREATE TABLE public.gen_page_reference(id bigint NOT NULL, grp bigint, flag boolean, label text COLLATE "C");
INSERT INTO public.gen_page_reference SELECT n, CASE WHEN n % 7 = 0 THEN NULL ELSE n % 4 END,
  CASE n % 3 WHEN 0 THEN NULL WHEN 1 THEN true ELSE false END, CASE WHEN n % 5 = 0 THEN NULL ELSE chr(97 + n % 6) END FROM generate_series(1, 40) n;
CREATE FUNCTION data_proxy.gen_page_condition(node jsonb) RETURNS text
LANGUAGE plpgsql IMMUTABLE SET search_path = pg_catalog AS $$
DECLARE child jsonb; parts text[] := ARRAY[]::text[];
BEGIN
  IF node ? 'op' THEN
    FOR child IN SELECT jsonb_array_elements(node -> 'args') LOOP parts := array_append(parts, data_proxy.gen_page_condition(child)); END LOOP;
    RETURN CASE node ->> 'op' WHEN 'not' THEN '(NOT ' || parts[1] || ')'
      ELSE '(' || array_to_string(parts, CASE node ->> 'op' WHEN 'or' THEN ' OR ' ELSE ' AND ' END) || ')' END;
  END IF;
  RETURN CASE node ->> 'operator'
    WHEN 'is_null' THEN format('%I IS NULL', node ->> 'column')
    WHEN 'is_not_null' THEN format('%I IS NOT NULL', node ->> 'column')
    WHEN 'distinct' THEN format('%I IS DISTINCT FROM %L', node ->> 'column', node ->> 'value')
    ELSE format('%I %s %L', node ->> 'column',
      CASE node ->> 'operator' WHEN 'eq' THEN '=' WHEN 'neq' THEN '<>' WHEN 'lt' THEN '<' WHEN 'lte' THEN '<=' WHEN 'gt' THEN '>' ELSE '>=' END,
      node ->> 'value') END;
END
$$;
CREATE FUNCTION data_proxy.gen_page_rows(request jsonb) RETURNS SETOF public.gen_page_reference
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE item jsonb; ordering text[] := ARRAY[]::text[]; conditions text[] := ARRAY[]::text[];
BEGIN
  FOR item IN SELECT jsonb_array_elements(request -> 'predicates') LOOP conditions := array_append(conditions, data_proxy.gen_page_condition(item)); END LOOP;
  FOR item IN SELECT jsonb_array_elements(request -> 'order_by') LOOP
    ordering := array_append(ordering, format('%I %s NULLS %s', item ->> 'column', item ->> 'direction', item ->> 'nulls'));
  END LOOP;
  RETURN QUERY EXECUTE 'SELECT * FROM public.gen_page_reference'
    || CASE WHEN cardinality(conditions) = 0 THEN '' ELSE ' WHERE ' || array_to_string(conditions, ' AND ') END
    || CASE WHEN cardinality(ordering) = 0 THEN '' ELSE ' ORDER BY ' || array_to_string(ordering, ', ') END
    || CASE WHEN request ? 'limit' THEN ' LIMIT ' || (request ->> 'limit') ELSE '' END;
END
$$;
CREATE FOREIGN TABLE public.fdw_gen_page(id bigint NOT NULL, grp bigint, flag boolean, label text COLLATE "C")
SERVER proxy_generated OPTIONS (read_function 'data_proxy.gen_page_rows', ordering 'true', unique_key 'id');

DO $$
DECLARE
  seed int := current_setting('generated.seed')::int;
  orders text[] := ARRAY['ORDER BY id', 'ORDER BY id DESC', 'ORDER BY grp NULLS LAST, id', 'ORDER BY grp DESC NULLS FIRST, id DESC',
    'ORDER BY label NULLS FIRST, grp, id', 'ORDER BY flag, label DESC NULLS LAST, id', 'ORDER BY id, grp'];
  wheres text[] := ARRAY['', '', 'WHERE grp = 1', 'WHERE grp IS NOT NULL AND label > ''b''', 'WHERE grp = 2 OR flag IS NULL',
    'WHERE NOT (label = ''a'' OR grp = 3)', 'WHERE id IS DISTINCT FROM 5', 'WHERE length(label) = 1', 'WHERE grp = 1 OR length(label) = 1', 'WHERE id > 100'];
  n int; where_clause text; order_clause text; query text; native text; actual text; mismatches int := 0;
BEGIN
  FOR n IN 1..300 LOOP
    where_clause := pg_temp.pick(wheres, seed, n, 1);
    order_clause := pg_temp.pick(orders, seed, n, 2);
    query := format('SELECT id FROM %%s %s %s LIMIT %s OFFSET %s', where_clause, order_clause,
      abs(hashtext(format('%s:%s:l', seed, n))) % 12, abs(hashtext(format('%s:%s:o', seed, n))) % 30);
    native := pg_temp.outcome(format(query, 'public.gen_page_reference'));
    actual := pg_temp.outcome(format(query, 'public.fdw_gen_page'));
    IF native IS DISTINCT FROM actual THEN
      mismatches := mismatches + 1;
      RAISE WARNING 'generated page % differs for seed %: %', n, seed, format(query, 'public.fdw_gen_page');
    END IF;
  END LOOP;
  IF mismatches > 0 THEN RAISE EXCEPTION '% generated pages differ from the native result (seed %)', mismatches, seed; END IF;
END
$$;
\echo ok - 300 generated pages with ties, NULL keys, exact and local qualifications match the native result

-- ==== Check: size and nesting boundaries ======================================

DO $$
DECLARE
  members bigint[] := (SELECT array_agg(g::bigint) FROM generate_series(-10000, 10000) g) || ARRAY[NULL, 9223372036854775807]::bigint[];
  expected bigint;
  actual bigint;
  nested text := 'flag';
BEGIN
  -- An array of 20003 members, with NULL and the int64 maximum among them.
  SELECT count(*) INTO expected FROM public.gen_reference WHERE id = ANY(members);
  SELECT count(*) INTO actual FROM public.fdw_gen WHERE id = ANY(members);
  IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION 'a large array changed the result: % versus %', actual, expected; END IF;

  -- 200 levels of NOT around one column. The planner must stay local or push exactly.
  FOR i IN 1..200 LOOP nested := format('NOT (%s)', nested); END LOOP;
  EXECUTE format('SELECT count(*) FROM public.gen_reference WHERE %s', nested) INTO expected;
  EXECUTE format('SELECT count(*) FROM public.fdw_gen WHERE %s', nested) INTO actual;
  IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION 'deep nesting changed the result: % versus %', actual, expected; END IF;
END
$$;
\echo ok - an array of 20003 members and 200 nested NOT levels keep the native result

-- ==== Check: generated option values ==========================================

DO $$
DECLARE
  seed int := current_setting('generated.seed')::int;
  alphabet text := '0123456789.eE+- xX,nNaAiIfF';
  n int;
  value text;
  length_ int;
  accepted int := 0;
  rejected int := 0;
BEGIN
  -- SET on a missing option raises 42704 in PostgreSQL itself, so start with a valid value.
  ALTER FOREIGN TABLE public.fdw_gen OPTIONS (ADD rows '1000');
  FOR n IN 1..200 LOOP
    length_ := abs(hashtext(format('%s:%s:len', seed, n))) % 13;
    value := '';
    FOR slot IN 1..length_ LOOP
      value := value || substr(alphabet, 1 + abs(hashtext(format('%s:%s:%s', seed, n, slot))) % length(alphabet), 1);
    END LOOP;
    BEGIN
      EXECUTE format('ALTER FOREIGN TABLE public.fdw_gen OPTIONS (SET rows %L)', value);
      EXECUTE 'EXPLAIN (FORMAT JSON) SELECT * FROM public.fdw_gen';
      accepted := accepted + 1;
    EXCEPTION WHEN OTHERS THEN
      IF SQLSTATE <> '22023' THEN
        RAISE EXCEPTION 'rows value % raised % (%), expected 22023', quote_literal(value), SQLSTATE, SQLERRM;
      END IF;
      rejected := rejected + 1;
    END;
  END LOOP;
  IF accepted = 0 OR rejected = 0 THEN
    RAISE EXCEPTION 'the option generator reached only one outcome: % accepted, % rejected', accepted, rejected;
  END IF;
END
$$;
\echo ok - 200 generated rows values either plan or raise 22023, and both outcomes occur

-- ==== Cleanup =================================================================

DROP FOREIGN TABLE public.fdw_gen, public.fdw_gen_tree, public.fdw_gen_page;
DROP FUNCTION data_proxy.gen_page_rows(jsonb), data_proxy.gen_page_condition(jsonb);
DROP TABLE public.gen_page_reference;
DROP FUNCTION data_proxy.gen_tree_rows(jsonb);
DROP TABLE public.gen_tree_reference;
DROP FUNCTION data_proxy.gen_rows(jsonb), data_proxy.gen_aggregates(jsonb);
DROP TABLE public.gen_reference;
DROP SERVER proxy_generated;
DROP EXTENSION pg_data_proxy;
SELECT 'pg_data_proxy generated cases passed';
