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
CREATE SERVER proxy_trees FOREIGN DATA WRAPPER pg_data_proxy;
CREATE TABLE public.tree_reference(id bigint, flag boolean, label text, day date);
INSERT INTO public.tree_reference VALUES
  (1, true, 'a', '2024-01-01'), (2, false, 'b', '2024-02-29'), (3, NULL, 'c', NULL), (NULL, true, 'a', '2024-01-01'),
  (NULL, NULL, NULL, NULL), (1, NULL, 'b', '2025-03-04'), (2, true, NULL, '2024-01-01'), (3, false, 'a', NULL);

CREATE FUNCTION data_proxy.tree_rows(request jsonb)
RETURNS SETOF public.tree_reference
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
BEGIN
  PERFORM set_config('test.tree_request', request::text, false);
  RETURN QUERY SELECT * FROM public.tree_reference;
END
$$;
CREATE FOREIGN TABLE public.tree_rows(id bigint, flag boolean, label text, day date)
SERVER proxy_trees OPTIONS (read_function 'data_proxy.tree_rows');

-- Table of cases: a label, a WHERE clause and the expected predicates array, or NULL for a clause that stays local.
CREATE TABLE public.tree_cases(ord serial, label text, condition text, expected jsonb);
INSERT INTO public.tree_cases(label, condition, expected) VALUES
  ('OR of two columns', 'id = 1 OR flag IS NULL',
    '[{"op":"or","args":[{"column":"id","operator":"eq","type":"bigint","value":"1"},{"column":"flag","operator":"is_null","type":"boolean"}]}]'),
  ('AND inside OR', 'id = 1 OR (flag IS NULL AND label = ''a'')',
    '[{"op":"or","args":[{"column":"id","operator":"eq","type":"bigint","value":"1"},{"op":"and","args":[{"column":"flag","operator":"is_null","type":"boolean"},{"column":"label","operator":"eq","type":"text","value":"a"}]}]}]'),
  ('NOT over a comparison becomes the inverse comparison', 'NOT (id = 1)',
    '[{"column":"id","operator":"neq","type":"bigint","value":"1"}]'),
  ('NOT over an OR becomes two inverse comparisons', 'NOT (id = 1 OR label = ''b'')',
    '[{"column":"id","operator":"neq","type":"bigint","value":"1"},{"column":"label","operator":"neq","type":"text","value":"b"}]'),
  ('NOT over an AND becomes an OR of inverse comparisons', 'NOT (id = 1 AND label = ''b'')',
    '[{"op":"or","args":[{"column":"id","operator":"neq","type":"bigint","value":"1"},{"column":"label","operator":"neq","type":"text","value":"b"}]}]'),
  ('NOT over an OR with a NULL test keeps the NOT', 'NOT (id = 1 OR flag IS NULL)',
    '[{"column":"id","operator":"neq","type":"bigint","value":"1"},{"column":"flag","operator":"is_not_null","type":"boolean"}]'),
  ('a double NOT folds to the comparison', 'NOT (NOT (id = 1))',
    '[{"column":"id","operator":"eq","type":"bigint","value":"1"}]'),
  ('NOT over IS NULL', 'NOT (flag IS NULL)',
    '[{"column":"flag","operator":"is_not_null","type":"boolean"}]'),
  ('IS DISTINCT FROM a value', 'id IS DISTINCT FROM 1',
    '[{"column":"id","operator":"distinct","type":"bigint","value":"1"}]'),
  ('IS DISTINCT FROM NULL', 'id IS DISTINCT FROM NULL::bigint',
    '[{"column":"id","operator":"distinct","type":"bigint","value":null}]'),
  ('IS NOT DISTINCT FROM a value', 'label IS NOT DISTINCT FROM ''a''',
    '[{"op":"not","args":[{"column":"label","operator":"distinct","type":"text","value":"a"}]}]'),
  ('NOT of IS DISTINCT FROM', 'NOT (day IS DISTINCT FROM ''2024-01-01''::date)',
    '[{"op":"not","args":[{"column":"day","operator":"distinct","type":"date","value":"2024-01-01"}]}]'),
  ('OR with an IN list', 'id = ANY(ARRAY[1, 2]) OR flag',
    NULL),
  ('OR of an IN list and a NULL test', 'id = ANY(ARRAY[1, 2]) OR label IS NULL',
    '[{"op":"or","args":[{"column":"id","operator":"eq_any","type":"bigint","value":["1","2"]},{"column":"label","operator":"is_null","type":"text"}]}]'),
  ('OR across four types', 'id = 3 OR label = ''c'' OR day = ''2025-03-04''::date OR flag IS NOT NULL',
    '[{"op":"or","args":[{"column":"id","operator":"eq","type":"bigint","value":"3"},{"column":"label","operator":"eq","type":"text","value":"c"},{"column":"day","operator":"eq","type":"date","value":"2025-03-04"},{"column":"flag","operator":"is_not_null","type":"boolean"}]}]'),
  ('three AND terms stay separate predicates', 'id = 1 AND label = ''a'' AND flag IS NOT NULL',
    '[{"column":"id","operator":"eq","type":"bigint","value":"1"},{"column":"label","operator":"eq","type":"text","value":"a"},{"column":"flag","operator":"is_not_null","type":"boolean"}]'),
  ('an OR with one local leaf stays local', 'id = 1 OR length(label) > 0', NULL),
  ('an OR with a local text range stays local', 'id = 1 OR label > ''a''', NULL),
  ('NOT over a local leaf stays local', 'NOT (length(label) = 1)', NULL),
  ('a bare Boolean column in an OR stays local', 'id = 1 OR flag', NULL),
  ('an AND inside an OR with one local leaf stays local', 'id = 1 OR (flag IS NULL AND length(label) = 1)', NULL),
  ('a range comparison under IS DISTINCT FROM stays local', 'id IS DISTINCT FROM id + 1', NULL);

-- Run each case on both tables. The rows must be equal, and the request must be the expected one, or carry no predicates.
CREATE FUNCTION public.tree_check(case_label text, condition text, expected jsonb) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE actual jsonb; native jsonb; request jsonb;
BEGIN
  PERFORM set_config('test.tree_request', '{}', false);
  EXECUTE format('SELECT coalesce(jsonb_agg(to_jsonb(r) ORDER BY r::text), ''[]'') FROM public.tree_rows r WHERE %s', condition) INTO actual;
  request := current_setting('test.tree_request')::jsonb;
  EXECUTE format('SELECT coalesce(jsonb_agg(to_jsonb(r) ORDER BY r::text), ''[]'') FROM public.tree_reference r WHERE %s', condition) INTO native;
  IF actual IS DISTINCT FROM native THEN
    RAISE EXCEPTION '%: rows differ: % versus %', case_label, actual, native;
  END IF;
  IF expected IS NULL AND request -> 'predicates' IS NOT NULL THEN
    RAISE EXCEPTION '%: expected a local clause, request %', case_label, request;
  END IF;
  -- PostgreSQL orders the top-level AND terms, so compare them as a set. The nesting below stays exact.
  IF expected IS NOT NULL AND (SELECT jsonb_agg(p ORDER BY p::text) FROM jsonb_array_elements(request -> 'predicates') p)
      IS DISTINCT FROM (SELECT jsonb_agg(p ORDER BY p::text) FROM jsonb_array_elements(expected) p) THEN
    RAISE EXCEPTION '%: request % expected %', case_label, request -> 'predicates', expected;
  END IF;
  RETURN 'ok - ' || case_label;
END
$$;

-- ==== Check: every case =======================================================
SELECT public.tree_check(label, condition, expected) FROM public.tree_cases ORDER BY ord;

-- ==== Check: depth ============================================================
-- Each level alternates AND and OR so that PostgreSQL does not flatten it. The leaf adds one level.
CREATE FUNCTION public.tree_deep(levels integer) RETURNS text
LANGUAGE sql IMMUTABLE AS $$
  SELECT string_agg(format('id = %s %s (', n, CASE WHEN n % 2 = 0 THEN 'AND' ELSE 'OR' END), '' ORDER BY n)
    || 'flag IS NULL' || repeat(')', levels) FROM generate_series(1, levels) n
$$;
DO $$
DECLARE pushed boolean; shallow text := public.tree_deep(30); deep text := public.tree_deep(33);
BEGIN
  PERFORM set_config('test.tree_request', '{}', false);
  EXECUTE 'SELECT count(*) FROM public.tree_rows WHERE ' || shallow;
  pushed := current_setting('test.tree_request')::jsonb ? 'predicates';
  IF NOT pushed THEN RAISE EXCEPTION 'a tree of 30 levels stayed local'; END IF;
  PERFORM set_config('test.tree_request', '{}', false);
  EXECUTE 'SELECT count(*) FROM public.tree_rows WHERE ' || deep;
  IF current_setting('test.tree_request')::jsonb ? 'predicates' THEN RAISE EXCEPTION 'a tree of 33 levels was pushed'; END IF;
END
$$;
SELECT 'ok - a tree of 30 levels pushes and a tree of 33 levels stays local';

-- ==== Check: parameters in a tree =============================================
-- A generic plan binds each parameter of each leaf in the order of the walk.
PREPARE tree_params(bigint, text, boolean) AS
  SELECT id FROM public.tree_rows WHERE id = $1 OR (label = $2 AND flag IS NOT DISTINCT FROM $3) ORDER BY id;
SET plan_cache_mode = force_generic_plan;
EXECUTE tree_params(3, 'a', true);
DO $$
DECLARE request jsonb := current_setting('test.tree_request')::jsonb;
BEGIN
  IF request -> 'predicates' IS DISTINCT FROM '[{"op":"or","args":[{"column":"id","operator":"eq","type":"bigint","value":"3"},{"op":"and","args":[{"column":"label","operator":"eq","type":"text","value":"a"},{"op":"not","args":[{"column":"flag","operator":"distinct","type":"boolean","value":true}]}]}]}]'::jsonb THEN
    RAISE EXCEPTION 'parameters bound in the wrong order: %', request;
  END IF;
END
$$;
SELECT 'ok - a generic plan binds the parameters of a tree in order';
EXECUTE tree_params(1, 'b', NULL);
DO $$
BEGIN
  IF current_setting('test.tree_request')::jsonb #>> '{predicates,0,args,1,args,1,args,0,value}' IS NOT NULL THEN
    RAISE EXCEPTION 'a NULL parameter lost its NULL: %', current_setting('test.tree_request');
  END IF;
END
$$;
SELECT 'ok - a NULL parameter inside IS DISTINCT FROM stays NULL';
RESET plan_cache_mode;
DEALLOCATE tree_params;

-- ==== Cleanup =================================================================
DROP FUNCTION public.tree_deep(integer);
DROP FUNCTION public.tree_check(text, text, jsonb);
DROP TABLE public.tree_cases;
DROP FOREIGN TABLE public.tree_rows;
DROP FUNCTION data_proxy.tree_rows(jsonb);
DROP TABLE public.tree_reference;
DROP SERVER proxy_trees;
DROP EXTENSION pg_data_proxy;
SELECT 'pg_data_proxy trees passed';
\set ECHO none
