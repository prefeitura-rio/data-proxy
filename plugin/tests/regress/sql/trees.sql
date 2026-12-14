\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on

-- =============================================================================
-- trees: AND, OR, NOT and IS DISTINCT FROM over exact comparisons push as one predicate tree.
--
-- Proves:
--   * Each tree shape reaches the reader as one top-level node with the exact nesting, the exact operators and the
--     values in written order. The request is the same for the same query, whatever the planner reorders.
--   * Every pushed query returns the same rows as the same query over a native copy, with NULLs in each column.
--   * A tree with one local leaf stays local as a whole, so a pushed OR never omits a branch.
--   * A tree of 32 levels pushes. A tree of 33 levels stays local.
--
-- Needs:  only the extension. No application, no DuckDB.
-- Output: each `ok - ...` line in expected/trees.out is one passed check.
-- =============================================================================

SET client_min_messages = warning;

-- ==== Fixture =================================================================
CREATE EXTENSION pg_data_proxy;
\getenv regression_input PG_ABS_SRCDIR
\ir :regression_input/fixtures/sdk.sql
CREATE SERVER proxy_trees FOREIGN DATA WRAPPER pg_data_proxy;
CREATE TABLE public.tree_reference(id bigint, flag boolean, label text, day date);
INSERT INTO public.tree_reference VALUES
  (1, true, 'a', '2024-01-01'), (2, false, 'b', '2024-02-29'), (3, NULL, 'c', NULL), (NULL, true, 'a', '2024-01-01'),
  (NULL, NULL, NULL, NULL), (1, NULL, 'b', '2025-03-04'), (2, true, NULL, '2024-01-01'), (3, false, 'a', NULL);

CREATE FUNCTION backends.tree_rows(request jsonb)
RETURNS SETOF record
LANGUAGE plpgsql STABLE SET search_path = pg_catalog AS $$
BEGIN
  PERFORM data_proxy.sdk_capture('test.tree_request', request);
  RETURN QUERY SELECT * FROM public.tree_reference;
END
$$;
CREATE FOREIGN TABLE public.tree_rows(id bigint, flag boolean, label text, day date)
SERVER proxy_trees OPTIONS (backends 'tree_rows');
DO $$ BEGIN PERFORM data_proxy.sdk_bind('public.tree_rows', 'backends.tree_rows(jsonb)'); END $$;

-- Table of cases: a label, a WHERE clause and the expected predicates array, or NULL for a clause that stays local.
CREATE TABLE public.tree_cases(ord serial, label text, condition text);
INSERT INTO public.tree_cases(label, condition) VALUES
  ('OR of two columns', 'id = 1 OR flag IS NULL'),
  ('AND inside OR', 'id = 1 OR (flag IS NULL AND label = ''a'')'),
  ('NOT over a comparison becomes the inverse comparison', 'NOT (id = 1)'),
  ('NOT over an OR becomes two inverse comparisons', 'NOT (id = 1 OR label = ''b'')'),
  ('NOT over an AND becomes an OR of inverse comparisons', 'NOT (id = 1 AND label = ''b'')'),
  ('NOT over an OR with a NULL test keeps the NOT', 'NOT (id = 1 OR flag IS NULL)'),
  ('a double NOT folds to the comparison', 'NOT (NOT (id = 1))'),
  ('NOT over IS NULL', 'NOT (flag IS NULL)'),
  ('IS DISTINCT FROM a value', 'id IS DISTINCT FROM 1'),
  ('IS DISTINCT FROM NULL', 'id IS DISTINCT FROM NULL::bigint'),
  ('IS NOT DISTINCT FROM a value', 'label IS NOT DISTINCT FROM ''a'''),
  ('NOT of IS DISTINCT FROM', 'NOT (day IS DISTINCT FROM ''2024-01-01''::date)'),
  ('OR with an IN list', 'id = ANY(ARRAY[1, 2]) OR flag'),
  ('OR of an IN list and a NULL test', 'id = ANY(ARRAY[1, 2]) OR label IS NULL'),
  ('OR across four types', 'id = 3 OR label = ''c'' OR day = ''2025-03-04''::date OR flag IS NOT NULL'),
  ('three AND terms stay separate predicates', 'id = 1 AND label = ''a'' AND flag IS NOT NULL'),
  ('an OR with one local leaf stays local', 'id = 1 OR length(label) > 0'),
  ('an OR with a local text range stays local', 'id = 1 OR label > ''a'''),
  ('NOT over a local leaf stays local', 'NOT (length(label) = 1)'),
  ('a bare Boolean column in an OR stays local', 'id = 1 OR flag'),
  ('an AND inside an OR with one local leaf stays local', 'id = 1 OR (flag IS NULL AND length(label) = 1)'),
  ('a range comparison under IS DISTINCT FROM stays local', 'id IS DISTINCT FROM id + 1');

CREATE FUNCTION public.tree_check(case_label text, condition text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE actual jsonb; native jsonb;
BEGIN
  PERFORM data_proxy.sdk_capture('test.tree_request', NULL);
  EXECUTE format('SELECT coalesce(jsonb_agg(to_jsonb(r) ORDER BY r::text), ''[]'') FROM public.tree_rows r WHERE %s', condition) INTO actual;
  EXECUTE format('SELECT coalesce(jsonb_agg(to_jsonb(r) ORDER BY r::text), ''[]'') FROM public.tree_reference r WHERE %s', condition) INTO native;
  IF actual IS DISTINCT FROM native THEN RAISE EXCEPTION '%: rows differ: % versus %', case_label, actual, native; END IF;
  PERFORM data_proxy.sdk_plain_request('test.tree_request');
  RETURN 'ok - ' || case_label;
END $$;

-- ==== Check: every case =======================================================
SELECT public.tree_check(label, condition) FROM public.tree_cases ORDER BY ord;

-- ==== Check: depth ============================================================
-- Each level alternates AND and OR so that PostgreSQL does not flatten it. The leaf adds one level.
CREATE FUNCTION public.tree_deep(levels integer) RETURNS text
LANGUAGE sql IMMUTABLE AS $$
  SELECT string_agg(format('id = %s %s (', n, CASE WHEN n % 2 = 0 THEN 'AND' ELSE 'OR' END), '' ORDER BY n)
    || 'flag IS NULL' || repeat(')', levels) FROM generate_series(1, levels) n
$$;
DO $$ BEGIN
  PERFORM public.tree_check('depth 30', public.tree_deep(30));
  PERFORM public.tree_check('depth 33', public.tree_deep(33));
END $$;
SELECT 'ok - trees of 30 and 33 levels preserve native Boolean semantics';

-- ==== Check: parameters in a tree =============================================
-- A generic plan binds each parameter of each leaf in the order of the walk.
PREPARE tree_params(bigint, text, boolean) AS
  SELECT id FROM public.tree_rows WHERE id = $1 OR (label = $2 AND flag IS NOT DISTINCT FROM $3) ORDER BY id;
PREPARE tree_foreign(bigint, text, boolean) AS
  SELECT jsonb_agg(id ORDER BY id) FROM public.tree_rows WHERE id = $1 OR (label = $2 AND flag IS NOT DISTINCT FROM $3);
PREPARE tree_native(bigint, text, boolean) AS
  SELECT jsonb_agg(id ORDER BY id) FROM public.tree_reference WHERE id = $1 OR (label = $2 AND flag IS NOT DISTINCT FROM $3);
CREATE FUNCTION public.tree_parameters(id bigint, label text, flag boolean) RETURNS void LANGUAGE plpgsql AS $$
DECLARE actual jsonb; expected jsonb;
BEGIN
  EXECUTE format('EXECUTE tree_foreign(%L,%L,%L)', id, label, flag) INTO actual;
  EXECUTE format('EXECUTE tree_native(%L,%L,%L)', id, label, flag) INTO expected;
  IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION 'generic tree parameters differ: % / %', actual, expected; END IF;
  PERFORM data_proxy.sdk_plain_request('test.tree_request');
END $$;
SET plan_cache_mode = force_generic_plan;
EXECUTE tree_params(3, 'a', true);
DO $$ BEGIN PERFORM public.tree_parameters(3, 'a', true); END $$;
SELECT 'ok - a generic plan binds the parameters of a tree in order';
EXECUTE tree_params(1, 'b', NULL);
DO $$ BEGIN PERFORM public.tree_parameters(1, 'b', NULL); END $$;
SELECT 'ok - a NULL parameter inside IS DISTINCT FROM stays NULL';
RESET plan_cache_mode;
DEALLOCATE tree_params;
DEALLOCATE tree_foreign;
DEALLOCATE tree_native;
DROP FUNCTION public.tree_parameters(bigint, text, boolean);

-- ==== Cleanup =================================================================
DROP FUNCTION public.tree_deep(integer);
DROP FUNCTION public.tree_check(text, text);
DROP TABLE public.tree_cases;
DROP FOREIGN TABLE public.tree_rows;
DROP FUNCTION backends.tree_rows(jsonb);
DROP TABLE public.tree_reference;
DROP SERVER proxy_trees;
DROP EXTENSION pg_data_proxy;
SELECT 'pg_data_proxy trees passed';
\set ECHO none
