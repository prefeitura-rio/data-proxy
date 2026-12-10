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
RETURNS TABLE(id bigint, flag boolean, payload text, code text, amount numeric(18,4), wide numeric(30,2))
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
CREATE FOREIGN TABLE public.reason_rows(id bigint, flag boolean, payload text, code text COLLATE "C", amount numeric(18,4), wide numeric(30,2))
SERVER proxy_reasons OPTIONS (read_function 'data_proxy.reason_rows',
  aggregate_function 'data_proxy.reason_results', aggregation 'true', ordering 'true');
-- A reader and a table with uuid and bytea columns.
CREATE FUNCTION data_proxy.reason_key_rows(request jsonb)
RETURNS TABLE(id uuid, raw bytea, day date, stamp timestamp, at timestamptz, clock time, padded char(4), amount numeric(18,4))
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
BEGIN
  RAISE EXCEPTION 'the reader ran during EXPLAIN';
END
$$;
CREATE FOREIGN TABLE public.reason_keys(id uuid, raw bytea, day date, stamp timestamp, at timestamptz, clock time,
  padded char(4), amount numeric(18,4))
SERVER proxy_reasons OPTIONS (read_function 'data_proxy.reason_key_rows', aggregate_function 'data_proxy.reason_results',
  aggregation 'true', ordering 'true');
-- The same reader with both switches off.
CREATE FOREIGN TABLE public.reason_paged(id bigint, flag boolean, payload text, code text COLLATE "C", amount numeric(18,4), wide numeric(30,2))
SERVER proxy_reasons OPTIONS (read_function 'data_proxy.reason_rows', aggregate_function 'data_proxy.reason_results',
  aggregation 'true', ordering 'true', unique_key 'id');
CREATE FOREIGN TABLE public.reason_off(id bigint, flag boolean, payload text, code text COLLATE "C", amount numeric(18,4), wide numeric(30,2))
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
  ('count over text', 'SELECT count(payload) FROM public.reason_rows', 'none'),
  ('min over text under the default collation', 'SELECT min(payload) FROM public.reason_rows', 'collation'),
  ('min over a C text column', 'SELECT min(code) FROM public.reason_rows', 'none'),
  ('max over a C text column', 'SELECT max(code) FROM public.reason_rows', 'none'),
  ('sum over text', 'SELECT sum(length(payload)) FROM public.reason_rows', 'function or operator'),
  ('a text grouping key under a deterministic collation', 'SELECT payload, count(*) FROM public.reason_rows GROUP BY payload', 'none'),
  ('a numeric grouping key', 'SELECT amount, count(*) FROM public.reason_rows GROUP BY amount', 'none'),
  ('a text grouping key with min of a numeric', 'SELECT payload, min(amount), max(amount) FROM public.reason_rows GROUP BY payload', 'none'),
  ('a date aggregate', 'SELECT min(day), max(day) FROM public.reason_keys', 'none'),
  ('a timestamptz aggregate', 'SELECT min(at), max(at) FROM public.reason_keys', 'none'),
  ('an aggregate outside the list', 'SELECT bit_and(id) FROM public.reason_rows', 'function or operator'),
  ('count over uuid', 'SELECT count(id) FROM public.reason_keys', 'none'),
  ('min over a time column', 'SELECT min(clock) FROM public.reason_keys', 'function or operator'),
  ('count over a time column', 'SELECT count(clock) FROM public.reason_keys', 'type'),
  ('a numeric(30,2) aggregate', 'SELECT sum(wide) FROM public.reason_rows', 'type'),
  ('an expression grouping key', 'SELECT id + 1, count(*) FROM public.reason_rows GROUP BY id + 1', 'function or operator, ordering key'),
  ('a text equality predicate', 'SELECT id FROM public.reason_rows WHERE payload = ''x''', 'none'),
  ('a text range under the default collation', 'SELECT id FROM public.reason_rows WHERE payload > ''x''', 'collation'),
  ('a text range on a C column', 'SELECT id FROM public.reason_rows WHERE code > ''x''', 'none'),
  ('a text range after COLLATE', 'SELECT id FROM public.reason_rows WHERE payload COLLATE "C" > ''x''', 'expression'),
  ('a text constant of 256 bytes', 'SELECT id FROM public.reason_rows WHERE payload = repeat(''x'', 256)', 'expression'),
  ('a char(n) predicate', 'SELECT id FROM public.reason_keys WHERE padded = ''a''', 'type'),
  ('a numeric predicate', 'SELECT id FROM public.reason_rows WHERE amount >= 1.5', 'none'),
  ('a numeric constant of 19 digits', 'SELECT id FROM public.reason_rows WHERE amount = 1234567890123456789', 'expression'),
  ('a limit without a unique key', 'SELECT id FROM public.reason_rows ORDER BY id LIMIT 5', 'no unique key'),
  ('a page with the unique key in the order', 'SELECT id FROM public.reason_paged ORDER BY id LIMIT 5 OFFSET 5', 'none'),
  ('a page with the key after a C column', 'SELECT id FROM public.reason_paged ORDER BY code, id LIMIT 5', 'none'),
  ('a page with a key under the default collation', 'SELECT id FROM public.reason_paged ORDER BY payload, id LIMIT 5', 'collation, no unique key'),
  ('a limit with an order that omits the key', 'SELECT id FROM public.reason_paged ORDER BY flag LIMIT 5', 'no unique key'),
  ('a limit with a local qualification', 'SELECT id FROM public.reason_paged WHERE length(payload) > 1 ORDER BY id LIMIT 5', 'function or operator, local qualification'),
  ('a limit that is a join', 'SELECT a.id FROM public.reason_paged a JOIN public.reason_paged b ON a.id = b.id ORDER BY a.id LIMIT 5', 'join'),
  ('a limit over a grouped query', 'SELECT flag, count(*) FROM public.reason_paged GROUP BY flag ORDER BY flag LIMIT 1', 'none'),
  ('a numeric sum', 'SELECT sum(amount) FROM public.reason_rows', 'none'),
  ('a numeric avg', 'SELECT avg(amount) FROM public.reason_rows', 'none'),
  ('a numeric min and max', 'SELECT min(amount), max(amount) FROM public.reason_rows', 'none'),
  ('a function in a predicate', 'SELECT id FROM public.reason_rows WHERE length(payload) > 0', 'function or operator'),
  ('arithmetic in a predicate', 'SELECT id FROM public.reason_rows WHERE id + 1 > 2', 'function or operator'),
  ('a text comparison after a cast', 'SELECT id FROM public.reason_rows WHERE id::text = ''2''', 'expression'),
  ('OR over two columns', 'SELECT id FROM public.reason_rows WHERE id = 1 OR flag IS NULL', 'none'),
  ('an AND inside an OR', 'SELECT id FROM public.reason_rows WHERE id = 1 OR (flag IS NULL AND payload = ''x'')', 'none'),
  ('NOT over a comparison', 'SELECT id FROM public.reason_rows WHERE NOT (id = 1)', 'none'),
  ('IS DISTINCT FROM', 'SELECT id FROM public.reason_rows WHERE id IS DISTINCT FROM 1', 'none'),
  ('IS NOT DISTINCT FROM', 'SELECT id FROM public.reason_rows WHERE id IS NOT DISTINCT FROM 1', 'none'),
  ('IS DISTINCT FROM with a range operator', 'SELECT id FROM public.reason_rows WHERE id IS DISTINCT FROM id + 1', 'function or operator'),
  ('an OR with one local leaf', 'SELECT id FROM public.reason_rows WHERE id = 1 OR length(payload) > 0', 'function or operator'),
  ('an OR with a local text range', 'SELECT id FROM public.reason_rows WHERE id = 1 OR payload > ''x''', 'collation'),
  ('a NOT over a local leaf', 'SELECT id FROM public.reason_rows WHERE NOT (length(payload) = 3)', 'function or operator'),
  ('an aggregate over an OR', 'SELECT count(*) FROM public.reason_rows WHERE id = 1 OR flag IS NULL', 'none'),
  ('a bare Boolean column in an OR', 'SELECT id FROM public.reason_rows WHERE id = 1 OR flag', 'expression'),
  ('an aggregate over a local OR', 'SELECT count(*) FROM public.reason_rows WHERE id = 1 OR length(payload) > 0', 'function or operator, local qualification'),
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
  ('ordering by a C column', 'SELECT id FROM public.reason_rows ORDER BY code', 'none'),
  ('ordering by text after COLLATE', 'SELECT id FROM public.reason_rows ORDER BY payload COLLATE "C"', 'ordering key'),
  ('ordering by an expression', 'SELECT id FROM public.reason_rows ORDER BY id + 1', 'ordering key'),
  ('ordering with the option off', 'SELECT id FROM public.reason_off ORDER BY id', 'ordering option off'),
  ('aggregation with the option off', 'SELECT count(*) FROM public.reason_off', 'aggregation option off');

-- Alternating AND and OR levels, which PostgreSQL does not flatten. A tree of 30 levels fits the limit of 32. A tree of 33 does not.
INSERT INTO public.reason_cases(label, query, expected)
SELECT format('a tree of %s levels', depth),
  'SELECT id FROM public.reason_rows WHERE ' || (SELECT string_agg(format('id = %s %s (', n, CASE WHEN n % 2 = 0 THEN 'AND' ELSE 'OR' END), '' ORDER BY n)
    FROM generate_series(1, depth) n) || 'flag IS NULL' || repeat(')', depth), expected
FROM (VALUES (30, 'none'), (33, 'expression')) AS t(depth, expected);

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
DROP FOREIGN TABLE public.reason_paged;
DROP FUNCTION data_proxy.reason_results(jsonb);
DROP FUNCTION data_proxy.reason_rows(jsonb);
DROP SERVER proxy_reasons;
DROP EXTENSION pg_data_proxy;
SELECT 'pg_data_proxy local reasons passed';
\set ECHO none
