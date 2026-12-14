\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on

-- =============================================================================
-- joins: joins and embeds over two foreign tables equal the same joins over plain tables.
--
-- Proves:
--   * Five join shapes (inner, left, orphans, empty, embed) give the same rows as the
--     same query over plain tables, for the subjects all, restricted, denied and missing.
--   * A NULL key never joins, a parent without children keeps NULL children, and a
--     hidden row never appears on either side.
--   * Reader calls follow the plan: a bare nested loop calls the inner reader once per
--     outer row, hash and merge joins read each side once, and a denied subject never
--     calls the inner reader.
--
-- Needs:  only the extension. No application, no DuckDB.
-- Output: each `ok - ...` line in expected/joins.out is one passed group of checks.
-- =============================================================================

SET client_min_messages = warning;
SET track_functions = 'all';

-- ==== Fixture =================================================================
CREATE EXTENSION pg_data_proxy;
\getenv regression_input PG_ABS_SRCDIR
\ir :regression_input/fixtures/sdk.sql
CREATE SERVER pg_data_proxy_test FOREIGN DATA WRAPPER pg_data_proxy;

-- Source rows. The owner column stands for the row policy of each reader.
CREATE TABLE public.join_parent_source(id bigint, name text, owner text);
CREATE TABLE public.join_child_source(id bigint, parent_id bigint, label text, owner text);
INSERT INTO public.join_parent_source VALUES
  (1, 'p1', 'restricted'), (2, 'p2', 'restricted'), (3, 'p3', 'other'),
  (4, 'p4-no-children', 'other'), (5, 'p5-no-children', 'restricted'),
  (NULL, 'null-parent', 'restricted');
INSERT INTO public.join_child_source VALUES
  (10, 1, 'c1', 'restricted'), (11, 1, 'c2', 'other'), (12, 2, 'c3', 'restricted'),
  (13, 3, 'c4', 'other'), (14, NULL, 'null-key', 'restricted'),
  (15, 99, 'orphan', 'restricted'), (16, 3, 'c5', 'restricted');

-- Readers apply the request subject. A denied or missing subject receives no rows.
CREATE FUNCTION backends.join_parents(jsonb) RETURNS SETOF record
LANGUAGE plpgsql STABLE SET search_path = pg_catalog AS $$
DECLARE subject text := current_setting('request.jwt.claims', true)::jsonb ->> 'sub';
BEGIN
  IF subject IS NULL OR subject = 'denied' THEN RETURN; END IF;
  RETURN QUERY SELECT p.id, p.name FROM public.join_parent_source p WHERE subject = 'all' OR p.owner = subject;
END $$;
CREATE FUNCTION backends.join_children(jsonb) RETURNS SETOF record
LANGUAGE plpgsql STABLE SET search_path = pg_catalog AS $$
DECLARE subject text := current_setting('request.jwt.claims', true)::jsonb ->> 'sub';
BEGIN
  IF subject IS NULL OR subject = 'denied' THEN RETURN; END IF;
  RETURN QUERY SELECT c.id, c.parent_id, c.label FROM public.join_child_source c WHERE subject = 'all' OR c.owner = subject;
END $$;
CREATE FOREIGN TABLE public.join_parents(id bigint, name text)
SERVER pg_data_proxy_test OPTIONS (backends 'join_parents');
DO $$ BEGIN PERFORM data_proxy.sdk_bind('public.join_parents', 'backends.join_parents(jsonb)'); END $$;
CREATE FOREIGN TABLE public.join_children(id bigint, parent_id bigint, label text)
SERVER pg_data_proxy_test OPTIONS (backends 'join_children');
DO $$ BEGIN PERFORM data_proxy.sdk_bind('public.join_children', 'backends.join_children(jsonb)'); END $$;

-- Helper: rebuild the plain reference tables from the same rule, written without the readers.
CREATE FUNCTION data_proxy.join_reference(subject text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  DROP TABLE IF EXISTS pg_temp.join_parent_ref, pg_temp.join_child_ref;
  CREATE TEMP TABLE join_parent_ref AS SELECT id, name FROM public.join_parent_source
    WHERE subject = 'all' OR (subject <> 'denied' AND owner = subject);
  CREATE TEMP TABLE join_child_ref AS SELECT id, parent_id, label FROM public.join_child_source
    WHERE subject = 'all' OR (subject <> 'denied' AND owner = subject);
END $$;

-- Helper: return the rows of a query as sorted JSON. %1$s is the parent table and %2$s the child.
CREATE FUNCTION data_proxy.join_json(shape text, parent text, child text) RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE result jsonb;
BEGIN
  EXECUTE format('SELECT coalesce(jsonb_agg(to_jsonb(q) ORDER BY to_jsonb(q)::text), ''[]'') FROM (' || shape || ') q', parent, child)
  INTO result;
  RETURN result;
END $$;

CREATE TABLE public.join_shapes(name text, shape text);
INSERT INTO public.join_shapes VALUES
  ('inner', 'SELECT p.id AS pid, p.name, c.id AS cid, c.label FROM %1$s p JOIN %2$s c ON c.parent_id = p.id'),
  ('left', 'SELECT p.id AS pid, p.name, c.id AS cid, c.label FROM %1$s p LEFT JOIN %2$s c ON c.parent_id = p.id'),
  ('orphans', 'SELECT c.id AS cid, c.parent_id, p.id AS pid FROM %2$s c LEFT JOIN %1$s p ON p.id = c.parent_id'),
  ('empty', 'SELECT p.id AS pid, c.id AS cid FROM %1$s p JOIN %2$s c ON c.parent_id = p.id AND c.label = ''absent'''),
  ('embed', 'SELECT p.id, p.name, e.children FROM %1$s p LEFT JOIN LATERAL (SELECT coalesce(jsonb_agg(jsonb_build_object(''id'', c.id, ''label'', c.label) ORDER BY c.id), ''[]'') AS children FROM %2$s c WHERE c.parent_id = p.id) e ON true');

-- Helper: measure reader calls and node executions of one plan, then reset the planner settings.
CREATE FUNCTION data_proxy.join_measure(shape text, settings jsonb) RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE
  parent_oid oid := 'backends.join_parents(jsonb)'::regprocedure;
  child_oid oid := 'backends.join_children(jsonb)'::regprocedure;
  parent_before bigint := coalesce(pg_stat_get_xact_function_calls(parent_oid), 0);
  child_before bigint := coalesce(pg_stat_get_xact_function_calls(child_oid), 0);
  plan jsonb;
  setting record;
BEGIN
  FOR setting IN SELECT key, value FROM jsonb_each_text(settings) LOOP
    EXECUTE format('SET LOCAL %I = %L', setting.key, setting.value);
  END LOOP;
  EXECUTE 'EXPLAIN (ANALYZE, TIMING OFF, SUMMARY OFF, FORMAT JSON) ' || format(shape, 'public.join_parents', 'public.join_children') INTO plan;
  FOR setting IN SELECT key FROM jsonb_each_text(settings) LOOP
    EXECUTE format('RESET %I', setting.key);
  END LOOP;
  RETURN jsonb_build_object(
    'parent_calls', coalesce(pg_stat_get_xact_function_calls(parent_oid), 0) - parent_before,
    'child_calls', coalesce(pg_stat_get_xact_function_calls(child_oid), 0) - child_before,
    'parent_loops', coalesce((SELECT sum((n ->> 'Actual Loops')::bigint) FROM jsonb_path_query(plan, 'strict $.**') n
      WHERE n ->> 'Node Type' = 'Foreign Scan' AND n ->> 'Relation Name' = 'join_parents'), 0),
    'child_loops', coalesce((SELECT sum((n ->> 'Actual Loops')::bigint) FROM jsonb_path_query(plan, 'strict $.**') n
      WHERE n ->> 'Node Type' = 'Foreign Scan' AND n ->> 'Relation Name' = 'join_children'), 0),
    'materialized', jsonb_path_exists(plan, 'strict $.** ? (@."Node Type" == "Materialize")'),
    'memoized', jsonb_path_exists(plan, 'strict $.** ? (@."Node Type" == "Memoize")'),
    'join', (SELECT n ->> 'Node Type' FROM jsonb_path_query(plan, 'strict $.**') n WHERE n ->> 'Node Type' ~ 'Join|Nested Loop' LIMIT 1));
END $$;


-- ==== Check: every shape equals the plain-table reference =====================
-- Every shape must equal the authorized plain-table reference for every subject.
DO $$
DECLARE
  subject text;
  shape record;
  foreign_rows jsonb;
  reference_rows jsonb;
BEGIN
  FOREACH subject IN ARRAY ARRAY['all', 'restricted', 'denied', 'missing'] LOOP
    PERFORM set_config('request.jwt.claims', json_build_object('sub', CASE WHEN subject = 'missing' THEN NULL ELSE subject END)::text, false);
    PERFORM data_proxy.join_reference(CASE WHEN subject = 'missing' THEN 'denied' ELSE subject END);
    FOR shape IN SELECT * FROM public.join_shapes LOOP
      foreign_rows := data_proxy.join_json(shape.shape, 'public.join_parents', 'public.join_children');
      reference_rows := data_proxy.join_json(shape.shape, 'pg_temp.join_parent_ref', 'pg_temp.join_child_ref');
      IF foreign_rows IS DISTINCT FROM reference_rows THEN
        RAISE EXCEPTION 'join % differs for subject %: % versus %', shape.name, subject, foreign_rows, reference_rows;
      END IF;
    END LOOP;
  END LOOP;
END $$;
\echo ok - 5 join shapes equal the plain-table result for the subjects all, restricted, denied and missing


-- ==== Check: known results ====================================================
-- Pin known results. A NULL key never joins, and a hidden row never appears on either side.
DO $$
DECLARE
  result jsonb;
BEGIN
  PERFORM set_config('request.jwt.claims', '{"sub":"all"}', false);
  result := data_proxy.join_json((SELECT shape FROM public.join_shapes WHERE name = 'left'), 'public.join_parents', 'public.join_children');
  IF jsonb_array_length(result) <> 8 THEN RAISE EXCEPTION 'unexpected left join size: %', result; END IF;
  IF NOT result @> '[{"pid": null, "cid": null, "name": "null-parent"}]' THEN
    RAISE EXCEPTION 'a NULL parent key matched a child: %', result;
  END IF;
  IF jsonb_path_exists(result, '$[*] ? (@.pid == 4 && @.cid != null)') THEN
    RAISE EXCEPTION 'a parent without children received a child';
  END IF;
  PERFORM set_config('request.jwt.claims', '{"sub":"restricted"}', false);
  result := data_proxy.join_json((SELECT shape FROM public.join_shapes WHERE name = 'inner'), 'public.join_parents', 'public.join_children');
  IF jsonb_path_exists(result, '$[*] ? (@.cid == 11 || @.cid == 13 || @.pid == 3 || @.pid == 4)') THEN
    RAISE EXCEPTION 'a hidden row appeared in a join: %', result;
  END IF;
  IF jsonb_array_length(result) <> 2 THEN RAISE EXCEPTION 'unexpected restricted join: %', result; END IF;
  PERFORM set_config('request.jwt.claims', '{"sub":"denied"}', false);
  result := data_proxy.join_json((SELECT shape FROM public.join_shapes WHERE name = 'left'), 'public.join_parents', 'public.join_children');
  IF result <> '[]' THEN RAISE EXCEPTION 'a denied subject received rows: %', result; END IF;
END $$;
\echo ok - a NULL key never joins, hidden rows never appear, and a denied subject gets no rows


-- ==== Check: reader calls per plan ============================================
-- Characterize the reader calls of each plan. A change in rescan behavior must change these checks.
DO $$
DECLARE
  shape text := (SELECT s.shape FROM public.join_shapes s WHERE s.name = 'left');
  outer_rows constant bigint := 6;
  measured jsonb;
BEGIN
  PERFORM set_config('request.jwt.claims', '{"sub":"all"}', false);

  measured := data_proxy.join_measure(shape, '{"enable_hashjoin":"off","enable_mergejoin":"off","enable_material":"off"}');
  IF measured ->> 'join' <> 'Nested Loop' OR (measured ->> 'materialized')::boolean OR (measured ->> 'memoized')::boolean THEN
    RAISE EXCEPTION 'expected a bare nested loop: %', measured;
  END IF;
  IF (measured ->> 'parent_calls')::bigint <> 1 OR (measured ->> 'child_calls')::bigint <> outer_rows THEN
    RAISE EXCEPTION 'a bare nested loop must call the inner reader once per outer row: %', measured;
  END IF;

  measured := data_proxy.join_measure(shape, '{"enable_nestloop":"off","enable_mergejoin":"off"}');
  IF measured ->> 'join' <> 'Hash Join' OR measured ->> 'parent_calls' <> '1' OR measured ->> 'child_calls' <> '1' THEN
    RAISE EXCEPTION 'a hash join must read each side once: %', measured;
  END IF;

  measured := data_proxy.join_measure(shape, '{"enable_nestloop":"off","enable_hashjoin":"off"}');
  IF measured ->> 'join' <> 'Merge Join' OR measured ->> 'parent_calls' <> '1' OR measured ->> 'child_calls' <> '1' THEN
    RAISE EXCEPTION 'a merge join must read each side once: %', measured;
  END IF;

  -- With materialization allowed the planner chooses. Calls must follow the plan it chose.
  measured := data_proxy.join_measure(shape, '{"enable_hashjoin":"off","enable_mergejoin":"off"}');
  IF (measured ->> 'child_calls')::bigint <> (measured ->> 'child_loops')::bigint
    OR (measured ->> 'parent_calls')::bigint <> (measured ->> 'parent_loops')::bigint THEN
    RAISE EXCEPTION 'reader calls differ from foreign scan executions: %', measured;
  END IF;
  IF (measured ->> 'materialized')::boolean AND measured ->> 'child_calls' <> '1' THEN
    RAISE EXCEPTION 'a materialized inner side must be read once: %', measured;
  END IF;
  IF (measured ->> 'memoized')::boolean THEN
    RAISE EXCEPTION 'no parameterized foreign path exists, so Memoize must not appear: %', measured;
  END IF;

  -- An embed is a lateral subquery. Its inner side reads the child reader for each parent row.
  measured := data_proxy.join_measure((SELECT s.shape FROM public.join_shapes s WHERE s.name = 'embed'),
    '{"enable_hashjoin":"off","enable_mergejoin":"off","enable_material":"off"}');
  IF measured ->> 'parent_calls' <> '1' OR (measured ->> 'child_calls')::bigint <> outer_rows THEN
    RAISE EXCEPTION 'an embed must call the child reader once per parent row: %', measured;
  END IF;

  -- A computed relationship inlines to a correlated subquery. It reads the child reader once per parent row.
  PERFORM set_config('request.jwt.claims', '{"sub":"all"}', false);
  measured := data_proxy.join_measure(
    'SELECT p.id, (SELECT coalesce(jsonb_agg(c), ''[]'') FROM %2$s c WHERE c.parent_id = p.id) FROM %1$s p', '{}');
  IF measured ->> 'parent_calls' <> '1' OR (measured ->> 'child_calls')::bigint <> outer_rows THEN
    RAISE EXCEPTION 'a correlated embed must call the child reader once per parent row: %', measured;
  END IF;

  -- A denied subject has no outer rows, so the inner reader is never called.
  PERFORM set_config('request.jwt.claims', '{"sub":"denied"}', false);
  measured := data_proxy.join_measure(shape, '{"enable_hashjoin":"off","enable_mergejoin":"off","enable_material":"off"}');
  IF measured ->> 'parent_calls' <> '0' OR measured ->> 'child_calls' <> '0' THEN
    RAISE EXCEPTION 'a denied subject must not call either backend: %', measured;
  END IF;
END $$;
\echo ok - nested loop calls the inner reader once per outer row, hash and merge joins read each side once
\echo ok - embeds call the child reader once per parent row, and a denied subject never calls it


-- ==== Cleanup =================================================================
DROP FOREIGN TABLE public.join_parents, public.join_children;
DROP FUNCTION backends.join_parents(jsonb), backends.join_children(jsonb),
  data_proxy.join_reference(text), data_proxy.join_json(text, text, text),
  data_proxy.join_measure(text, jsonb);
DROP TABLE public.join_shapes, public.join_parent_source, public.join_child_source;
DROP SERVER pg_data_proxy_test;
DROP EXTENSION pg_data_proxy;
SELECT 'pg_data_proxy joins passed';
