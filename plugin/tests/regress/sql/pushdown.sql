\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on

-- =============================================================================
-- pushdown: the plan names the work that reaches DuckDB, and every query equals the native result.
--
-- Proves:
--   * For each case in the table, EXPLAIN reports the aggregation, the ordering keys and the predicates that
--     the plugin pushes to DuckDB, or says that PostgreSQL keeps the work. The case also returns the same
--     rows as the same query over a native copy of the table.
--   * 300 generated queries over the foreign table return the same rows as the same query over
--     plugin_test.differential_reference. The queries mix predicates (comparisons, NULL tests, arrays with
--     NULL, NOT, OR), orderings and aggregates with and without GROUP BY. Values include the
--     int64 limits and NULL.
--   * 300 generated predicate trees of AND, OR, NOT and IS DISTINCT FROM over four column
--     types, up to four levels deep, return the same rows as the native table.
--
-- Reach: this is a differential run on generated SQL, not coverage-guided fuzzing. The same seed
-- always builds the same queries. Print the seed with `\echo` and rerun with `--set=seed=<n>`
-- to reproduce a failure.
--
-- Needs:  the application fixture, DuckLake and S3. It copies the seven fixture rows into its own tables.
-- Output: each `ok - ...` line in expected/differential.out is one passed group of checks.
-- =============================================================================

\if :{?seed}
\else
  \set seed 20260101
\endif

\o /dev/null
SET client_min_messages = warning;
SELECT duckdb.raw_query('LOAD httpfs; LOAD postgres_scanner; LOAD ducklake');
SELECT duckdb.raw_query($q$ATTACH 'ducklake:ducklake_catalog' AS differential_writer
(DATA_PATH 's3://test-bucket/plugin/', METADATA_SCHEMA 'default__plugin')$q$);
SELECT duckdb.raw_query($q$CREATE TABLE differential_writer.differential_rows AS SELECT * FROM differential_writer.rows
WHERE name IN ('alpha','beta','charlie','delta','null-id','minimum','maximum')$q$);
CREATE TABLE plugin_test.differential_reference AS SELECT * FROM plugin_test.reference
WHERE name IN ('alpha','beta','charlie','delta','null-id','minimum','maximum');
GRANT SELECT ON plugin_test.differential_reference TO "user";
SELECT plugin_test.publish('differential', '[{"backend":"duckdb","source":"ducklake","coverage":"synced","reference":"differential_rows"}]');
SELECT plugin_test.authenticate('all');
SELECT set_config('generated.seed', :'seed', false);
\o
\echo seed :seed
\o /dev/null
SET ROLE dp_api;

-- Pick one element of a list, from the seed, a case number and a slot number.
CREATE FUNCTION pg_temp.pick(items text[], seed int, n int, slot int) RETURNS text
LANGUAGE sql IMMUTABLE AS $$
  SELECT items[1 + abs(hashtext(format('%s:%s:%s', seed, n, slot))) % cardinality(items)]
$$;

-- Run a query and return its rows as sorted JSON.
CREATE FUNCTION pg_temp.outcome(query text) RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE result jsonb;
BEGIN
  EXECUTE 'SELECT coalesce(jsonb_agg(to_jsonb(r) ORDER BY to_jsonb(r)::text), ''[]'') FROM (' || query || ') r' INTO result;
  RETURN result;
END
$$;

-- Return what the plan of a query reports about its first foreign scan.
CREATE FUNCTION pg_temp.pushed(query text) RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE plan jsonb; scan jsonb;
BEGIN
  EXECUTE 'EXPLAIN (FORMAT JSON, COSTS OFF) ' || query INTO plan;
  scan := jsonb_path_query_first(plan, '$.** ? (@."Node Type" == "Foreign Scan")');
  RETURN jsonb_build_object('aggregation', scan ->> 'pg_data_proxy aggregation', 'ordering keys', (scan ->> 'pg_data_proxy ordering keys')::int,
    'candidates', (scan ->> 'pg_data_proxy predicate candidates')::int, 'predicates', scan ->> 'pg_data_proxy predicates');
END
$$;

-- ==== Check: the plan names the pushed work ===================================
-- `:rows` stands for the foreign table, and for the native copy in the comparison.
-- A predicate on bigint, boolean NULL tests, numeric and timestamp columns, IN lists and an OR of exact comparisons
-- reach DuckDB. A function, a cast, a bare boolean and a jsonb column stay in PostgreSQL. Text predicates use C collation.
-- DuckDB computes count, sum, avg, min and max, with or without a group. DISTINCT, FILTER, HAVING
-- and joins stay in PostgreSQL. DuckLake declares no row order, so PostgreSQL always sorts.
DO $$
DECLARE
  c record;
  pushed constant text := 'backend exact, PostgreSQL recheck';
  local constant text := 'PostgreSQL-local';
  exact constant text := 'backend exact';
BEGIN
  FOR c IN SELECT * FROM (VALUES
    ('SELECT id FROM :rows WHERE id = 1', local, 1, pushed),
    ('SELECT id FROM :rows WHERE id <> 2', local, 1, pushed),
    ('SELECT id FROM :rows WHERE id < 5', local, 1, pushed),
    ('SELECT id FROM :rows WHERE id IS NULL', local, 1, pushed),
    ('SELECT id FROM :rows WHERE id IS NOT NULL', local, 1, pushed),
    ('SELECT id FROM :rows WHERE flag IS NULL', local, 1, pushed),
    ('SELECT id FROM :rows WHERE id = ANY(ARRAY[1, 2, NULL]::bigint[])', local, 1, pushed),
    ('SELECT id FROM :rows WHERE id <> ALL(ARRAY[1, 2]::bigint[])', local, 1, pushed),
    ('SELECT id FROM :rows WHERE id = 1 OR id = 2', local, 1, pushed),
    ('SELECT id FROM :rows WHERE id IS DISTINCT FROM 1', local, 1, pushed),
    ('SELECT id FROM :rows WHERE amount > 1', local, 1, pushed),
    ('SELECT id FROM :rows WHERE amount IS NULL', local, 1, pushed),
    ('SELECT id FROM :rows WHERE stamp > ''2026-01-01''::timestamp', local, 1, pushed),
    ('SELECT id FROM :rows WHERE stamp = ''2026-01-02 03:04:05''::timestamp', local, 1, pushed),
    ('SELECT id FROM :rows WHERE stamp IS NULL', local, 1, pushed),
    ('SELECT id FROM :rows WHERE id = 1 AND length(name) > 1', local, 1, pushed),
    ('SELECT id FROM :rows WHERE (id = 1 OR id = 2) AND NOT flag', local, 1, pushed),
    ('SELECT id FROM :rows WHERE flag', local, 0, local),
    ('SELECT id FROM :rows WHERE NOT flag', local, 0, local),
    ('SELECT id FROM :rows WHERE length(name) > 3', local, 0, local),
    ('SELECT id FROM :rows WHERE id::numeric > 1', local, 0, local),
    ('SELECT id FROM :rows WHERE name LIKE ''a%''', local, 1, pushed),
    ('SELECT id FROM :rows WHERE name = ''alpha''', local, 1, pushed),
    ('SELECT id FROM :rows WHERE name > ''b''', local, 1, pushed),
    ('SELECT id FROM :rows WHERE payload IS NULL', local, 0, local),
    ('SELECT id FROM :rows ORDER BY id', local, 0, local),
    ('SELECT id FROM :rows ORDER BY id DESC NULLS FIRST', local, 0, local),
    ('SELECT id FROM :rows ORDER BY flag, id', local, 0, local),
    ('SELECT id FROM :rows ORDER BY name', local, 0, local),
    ('SELECT id FROM :rows ORDER BY id LIMIT 2', local, 0, local),
    ('SELECT count(*) FROM :rows', exact, 0, local),
    ('SELECT count(id), min(id), max(id) FROM :rows', exact, 0, local),
    ('SELECT sum(id) FROM :rows', exact, 0, local),
    ('SELECT avg(amount), sum(amount) FROM :rows', exact, 0, local),
    ('SELECT flag, count(*) FROM :rows GROUP BY flag', exact, 0, local),
    ('SELECT count(DISTINCT id) FROM :rows', local, 0, local),
    ('SELECT count(*) FILTER (WHERE flag) FROM :rows', local, 0, local),
    ('SELECT flag, count(*) FROM :rows GROUP BY flag HAVING count(*) > 1', local, 0, local),
    ('SELECT min(name) FROM :rows', exact, 0, local),
    ('SELECT count(name) FROM :rows', exact, 0, local),
    ('SELECT count(*) FROM :rows WHERE length(name) > 1', local, 0, local),
    ('SELECT a.id FROM :rows a JOIN :rows b ON a.id = b.id', local, 0, local)
  ) AS v(query, aggregation, candidates, predicates)
  LOOP
    IF pg_temp.pushed(replace(c.query, ':rows', 'default__plugin.differential')) IS DISTINCT FROM jsonb_build_object(
      'aggregation', c.aggregation, 'ordering keys', 0, 'candidates', c.candidates, 'predicates', c.predicates) THEN
      RAISE EXCEPTION 'wrong pushdown for %: %', c.query, pg_temp.pushed(replace(c.query, ':rows', 'default__plugin.differential'));
    END IF;
    IF pg_temp.outcome(replace(c.query, ':rows', 'plugin_test.differential_reference'))
      IS DISTINCT FROM pg_temp.outcome(replace(c.query, ':rows', 'default__plugin.differential')) THEN
      RAISE EXCEPTION 'rows differ from the native result for %', c.query;
    END IF;
  END LOOP;
END
$$;
\echo ok - the plan reports each pushed predicate, aggregate and kept-local shape, and the rows equal the native result

-- ==== Check: generated queries equal the native result ========================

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
    'count(*)', 'count(id)', 'min(id)', 'max(id)', 'count(flag)', 'count(t.*)'];
  n int;
  parts text[];
  slot int;
  where_clause text;
  list text;
  query text;
  native text;
  actual text;
  mismatches int := 0;
BEGIN
  FOR n IN 1..300 LOOP
    parts := ARRAY[]::text[];
    FOR slot IN 1..(abs(hashtext(format('%s:%s:w', seed, n))) % 4) LOOP
      parts := array_append(parts, format(pg_temp.pick(predicates, seed, n, slot),
        pg_temp.pick(values_, seed, n, 10 + slot), pg_temp.pick(values_, seed, n, 20 + slot)));
    END LOOP;
    where_clause := CASE WHEN cardinality(parts) = 0 THEN '' ELSE ' WHERE ' || array_to_string(parts, ' AND ') END;

    IF n % 2 = 0 THEN
      list := pg_temp.pick(aggregates, seed, n, 30) || ', ' || pg_temp.pick(aggregates, seed, n, 31);
      query := CASE WHEN n % 4 = 0 THEN format('SELECT flag, %s FROM %%s t%s GROUP BY flag', list, where_clause)
                    ELSE format('SELECT %s FROM %%s t%s', list, where_clause) END;
    ELSE
      query := format('SELECT id, flag, name FROM %%s t%s%s', where_clause, pg_temp.pick(orders, seed, n, 40));
    END IF;

    native := pg_temp.outcome(format(query, 'plugin_test.differential_reference'));
    actual := pg_temp.outcome(format(query, 'default__plugin.differential'));
    IF native IS DISTINCT FROM actual THEN
      mismatches := mismatches + 1;
      RAISE WARNING 'generated case % differs for seed %: % -- % / %', n, seed, format(query, 'default__plugin.differential'), native, actual;
    END IF;
  END LOOP;
  IF mismatches > 0 THEN
    RAISE EXCEPTION '% generated queries differ from the native result (seed %)', mismatches, seed;
  END IF;
END
$$;
\echo ok - 300 generated queries match the native result

-- ==== Check: generated predicate trees equal the native result ================
-- Each tree nests AND, OR and NOT over leaves of four column types, up to four levels, with NULLs in every column.

-- Build one random tree as SQL text. Depth 0 is a leaf. A deeper node is AND, OR or NOT over smaller trees.
CREATE FUNCTION pg_temp.tree(seed int, n int, path text, depth int) RETURNS text
LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
  leaves text[] := ARRAY[
    'id = 1', 'id = 2', 'id <> 1', 'id < 2', 'id >= 2', 'id IS NULL', 'id IS NOT NULL', 'id IS DISTINCT FROM 1',
    'id IS NOT DISTINCT FROM NULL::bigint', 'id = ANY(ARRAY[1, NULL]::bigint[])', 'id <> ALL(ARRAY[2, 3]::bigint[])',
    'flag = true', 'flag IS NULL', 'flag IS NOT NULL', 'flag IS DISTINCT FROM false',
    'name = ''alpha''', 'name <> ''beta''', 'name IS NULL', 'name IS DISTINCT FROM ''alpha''', 'name = ANY(ARRAY[''alpha'', NULL])',
    'name COLLATE "C" > ''b''', 'stamp = ''2026-01-02 03:04:05''::timestamp', 'stamp > ''2026-01-02''::timestamp', 'stamp IS NULL',
    'stamp IS DISTINCT FROM ''2026-01-02 03:04:05''::timestamp', 'length(name) = 5', 'flag'];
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
  mismatches int := 0;
BEGIN
  FOR n IN 1..300 LOOP
    tree := pg_temp.tree(seed, n, '', 4);
    IF pg_temp.outcome(format('SELECT id, flag, name, stamp FROM plugin_test.differential_reference WHERE %s', tree))
      IS DISTINCT FROM pg_temp.outcome(format('SELECT id, flag, name, stamp FROM default__plugin.differential WHERE %s', tree)) THEN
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

RESET ROLE;
\o
SELECT 'pg_data_proxy pushdown passed';
