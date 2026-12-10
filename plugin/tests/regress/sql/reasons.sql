\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on

-- =============================================================================
-- reasons: EXPLAIN names the public reason that work stays in PostgreSQL.
--
-- Proves:
--   * Each rejection category prints its fixed reason under `pg_data_proxy local reasons`:
--     join, HAVING, query shape, aggregate modifier, function or operator, type,
--     collation, expression, local qualification, ordering key and the two option switches.
--   * A uuid predicate and a uuid ordering are pushed. A bytea predicate stays local with the reason type.
--   * A pushed query prints `none`.
--   * EXPLAIN never runs a reader. Both readers raise when they run.
--   * Two subjects see the same reasons for the same query.
--
-- Reach: fallback-source restrictions live in the reader views, not in C. They have no
-- reason here. The reason `unsafe qualification` has no case: PostgreSQL keeps a leaky
-- qualification above a security barrier before the scan sees it.
--
-- Add a case: add a row to `reason_cases`. `expected` lists the reasons in the order of
-- the table in docs/dev/plugin.md, separated by a comma and a space.
--
-- Needs:  only the extension. No application, no DuckDB.
-- Output: one `ok - <case> -> <reasons>` line per case.
-- =============================================================================

SET client_min_messages = warning;

-- ==== Fixture =================================================================
CREATE EXTENSION pg_data_proxy;
CREATE SERVER proxy_reasons FOREIGN DATA WRAPPER pg_data_proxy;

-- Readers: any call is a failure, because EXPLAIN must not run a reader.
CREATE FUNCTION data_proxy.reason_rows(request jsonb)
RETURNS TABLE(id bigint, flag boolean, payload text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
BEGIN
  RAISE EXCEPTION 'the reader ran during EXPLAIN';
END
$$;
CREATE FUNCTION data_proxy.reason_results(request jsonb) RETURNS TABLE(result text[])
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
BEGIN
  RAISE EXCEPTION 'the aggregate reader ran during EXPLAIN';
END
$$;
CREATE FOREIGN TABLE public.reason_rows(id bigint, flag boolean, payload text)
SERVER proxy_reasons OPTIONS (read_function 'data_proxy.reason_rows',
  aggregate_function 'data_proxy.reason_results', aggregation 'true', ordering 'true');
-- A reader and a table with uuid and bytea columns.
CREATE FUNCTION data_proxy.reason_key_rows(request jsonb)
RETURNS TABLE(id uuid, raw bytea, day date, stamp timestamp, at timestamptz, clock time)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
BEGIN
  RAISE EXCEPTION 'the reader ran during EXPLAIN';
END
$$;
CREATE FOREIGN TABLE public.reason_keys(id uuid, raw bytea, day date, stamp timestamp, at timestamptz, clock time)
SERVER proxy_reasons OPTIONS (read_function 'data_proxy.reason_key_rows', ordering 'true');
-- The same reader with both switches off.
CREATE FOREIGN TABLE public.reason_off(id bigint, flag boolean, payload text)
SERVER proxy_reasons OPTIONS (read_function 'data_proxy.reason_rows');

-- Helper: the distinct reasons of every foreign scan in the plan of one query.
CREATE FUNCTION public.reasons_of(query text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE plan jsonb; found text;
BEGIN
  EXECUTE 'EXPLAIN (FORMAT JSON) ' || query INTO plan;
  SELECT string_agg(reason, ' | ' ORDER BY reason) INTO found FROM (
    SELECT DISTINCT node ->> 'pg_data_proxy local reasons' AS reason
    FROM jsonb_path_query(plan, 'strict $.**') AS node
    WHERE jsonb_typeof(node) = 'object' AND node ? 'pg_data_proxy local reasons'
  ) AS reasons;
  RETURN coalesce(found, 'no foreign scan');
END
$$;

CREATE TABLE public.reason_cases(ord serial, label text, query text, expected text);
INSERT INTO public.reason_cases(label, query, expected) VALUES
  ('a pushed predicate', 'SELECT id FROM public.reason_rows WHERE id > 1', 'none'),
  ('a pushed aggregate', 'SELECT flag, count(*) FROM public.reason_rows GROUP BY flag', 'none'),
  ('a pushed ordering', 'SELECT id FROM public.reason_rows WHERE id > 1 ORDER BY id', 'none'),
  ('a join', 'SELECT a.id FROM public.reason_rows a JOIN public.reason_rows b ON a.id = b.id', 'join'),
  ('HAVING', 'SELECT flag, count(*) FROM public.reason_rows GROUP BY flag HAVING count(*) > 1', 'HAVING'),
  ('ROLLUP', 'SELECT flag, count(*) FROM public.reason_rows GROUP BY ROLLUP (flag)', 'query shape'),
  ('count DISTINCT', 'SELECT count(DISTINCT id) FROM public.reason_rows', 'aggregate modifier'),
  ('an aggregate outside the list', 'SELECT stddev(id) FROM public.reason_rows', 'function or operator'),
  ('an aggregate over text', 'SELECT count(payload) FROM public.reason_rows', 'collation'),
  ('a text grouping key', 'SELECT payload, count(*) FROM public.reason_rows GROUP BY payload', 'collation'),
  ('an expression grouping key', 'SELECT id + 1, count(*) FROM public.reason_rows GROUP BY id + 1', 'function or operator, ordering key'),
  ('a text predicate', 'SELECT id FROM public.reason_rows WHERE payload = ''x''', 'collation'),
  ('a function in a predicate', 'SELECT id FROM public.reason_rows WHERE length(payload) > 0', 'function or operator'),
  ('arithmetic in a predicate', 'SELECT id FROM public.reason_rows WHERE id + 1 > 2', 'function or operator'),
  ('a text comparison after a cast', 'SELECT id FROM public.reason_rows WHERE id::text = ''2''', 'collation'),
  ('OR over two columns', 'SELECT id FROM public.reason_rows WHERE id = 1 OR flag IS NULL', 'expression'),
  ('a predicate without a column', 'SELECT id FROM public.reason_rows WHERE now() > timestamptz ''2000-01-01''', 'expression'),
  ('a local predicate under an aggregate', 'SELECT count(*) FROM public.reason_rows WHERE length(payload) > 0', 'function or operator, local qualification'),
  ('a pushed uuid predicate', 'SELECT id FROM public.reason_keys WHERE id = ''a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11''', 'none'),
  ('a pushed uuid ordering', 'SELECT id FROM public.reason_keys ORDER BY id', 'none'),
  ('a uuid range comparison', 'SELECT id FROM public.reason_keys WHERE id > ''00000000-0000-0000-0000-000000000001''', 'function or operator'),
  ('a pushed date predicate', 'SELECT id FROM public.reason_keys WHERE day >= ''2026-03-08''', 'none'),
  ('a pushed timestamp ordering', 'SELECT id FROM public.reason_keys ORDER BY stamp DESC', 'none'),
  ('a pushed timestamptz predicate', 'SELECT id FROM public.reason_keys WHERE at > ''2026-03-08 06:59:59+00''', 'none'),
  ('a time predicate', 'SELECT id FROM public.reason_keys WHERE clock = ''12:00:00''', 'type'),
  ('a date against a timestamp', 'SELECT id FROM public.reason_keys WHERE day = stamp', 'expression'),
  ('a timestamptz against now()', 'SELECT id FROM public.reason_keys WHERE at > now()', 'function or operator'),
  ('an infinite date constant', 'SELECT id FROM public.reason_keys WHERE day = ''infinity''', 'expression'),
  ('a bytea predicate', 'SELECT id FROM public.reason_keys WHERE raw = ''\x41''', 'type'),
  ('ordering by text', 'SELECT id FROM public.reason_rows ORDER BY payload', 'collation'),
  ('ordering by an expression', 'SELECT id FROM public.reason_rows ORDER BY id + 1', 'ordering key'),
  ('ordering with the option off', 'SELECT id FROM public.reason_off ORDER BY id', 'ordering option off'),
  ('aggregation with the option off', 'SELECT count(*) FROM public.reason_off', 'aggregation option off');

-- ==== Check: reasons ==========================================================
-- Each case runs under two subjects. The reasons must equal the expected text and each other.
DO $$
DECLARE
  current_case public.reason_cases;
  first_subject text;
  second_subject text;
  failures text := '';
BEGIN
  FOR current_case IN SELECT * FROM public.reason_cases ORDER BY ord LOOP
    PERFORM set_config('request.jwt.claims', '{"sub":"all"}', true);
    first_subject := public.reasons_of(current_case.query);
    PERFORM set_config('request.jwt.claims', '{"sub":"denied"}', true);
    second_subject := public.reasons_of(current_case.query);
    IF first_subject IS DISTINCT FROM second_subject THEN
      failures := failures || format(E'\n  %s: subjects differ: %s and %s', current_case.label, first_subject, second_subject);
    ELSIF first_subject IS DISTINCT FROM current_case.expected THEN
      failures := failures || format(E'\n  %s: expected %s, observed %s', current_case.label, current_case.expected, first_subject);
    END IF;
  END LOOP;
  IF failures <> '' THEN
    RAISE EXCEPTION 'reason mismatches:%', failures;
  END IF;
END
$$;
SELECT 'ok - ' || label || ' -> ' || expected FROM public.reason_cases ORDER BY ord;

-- ==== Cleanup =================================================================
DROP TABLE public.reason_cases;
DROP FUNCTION public.reasons_of(text);
DROP FOREIGN TABLE public.reason_keys;
DROP FUNCTION data_proxy.reason_key_rows(jsonb);
DROP FOREIGN TABLE public.reason_off;
DROP FOREIGN TABLE public.reason_rows;
DROP FUNCTION data_proxy.reason_results(jsonb);
DROP FUNCTION data_proxy.reason_rows(jsonb);
DROP SERVER proxy_reasons;
DROP EXTENSION pg_data_proxy;
SELECT 'pg_data_proxy local reasons passed';
\set ECHO none
