-- Measure PostgreSQL text output and input per type, and the request cost of large IN lists.
-- Diagnostic only. Expect psql variables :samples and :warmups.
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
SET client_min_messages = warning;
SELECT set_config('prof.samples', :'samples', false) AS ignored \gset
SELECT set_config('prof.warmups', :'warmups', false) AS ignored \gset
CREATE EXTENSION pg_data_proxy;
CREATE SERVER prof_server FOREIGN DATA WRAPPER pg_data_proxy;

CREATE TABLE conv AS
SELECT i::bigint AS id, i % 2 = 0 AS flag, 'name-' || i AS name,
  (i % 100000)::numeric(10,2) / 100 AS amount,
  timestamp '2026-01-01' + make_interval(secs => i) AS stamp,
  ('{"k":[' || i || ',null],"s":"v"}')::jsonb AS payload
FROM generate_series(0, 49999) AS i;
CREATE TABLE conv_text AS
SELECT id::text AS id, flag::text AS flag, name, amount::text AS amount, stamp::text AS stamp, payload::text AS payload FROM conv;
ANALYZE conv; ANALYZE conv_text;

CREATE TABLE conv_cases(label text, query text, ord int);
INSERT INTO conv_cases VALUES
  ('base: count text', 'SELECT count(id) FROM conv_text', 1),
  ('out bigint', 'SELECT count(id::text) FROM conv', 2),
  ('out boolean', 'SELECT count(flag::text) FROM conv', 3),
  ('out text', 'SELECT count(name::text) FROM conv', 4),
  ('out numeric', 'SELECT count(amount::text) FROM conv', 5),
  ('out timestamp', 'SELECT count(stamp::text) FROM conv', 6),
  ('out jsonb', 'SELECT count(payload::text) FROM conv', 7),
  ('in bigint', 'SELECT count(id::bigint) FROM conv_text', 8),
  ('in boolean', 'SELECT count(flag::boolean) FROM conv_text', 9),
  ('in text', 'SELECT count(name::text) FROM conv_text', 10),
  ('in numeric(10,2)', 'SELECT count(amount::numeric(10,2)) FROM conv_text', 11),
  ('in timestamp', 'SELECT count(stamp::timestamp) FROM conv_text', 12),
  ('in jsonb', 'SELECT count(payload::jsonb) FROM conv_text', 13);
CREATE TABLE conv_samples(label text, ms float8);

-- Rotate case order per iteration, then drop the warmups.
DO $$
DECLARE
  samples int := current_setting('prof.samples')::int;
  warmups int := current_setting('prof.warmups')::int;
  cases conv_cases[];
  item conv_cases;
  started timestamptz;
  total int;
  ignored bigint;
BEGIN
  SELECT array_agg(c ORDER BY c.ord) INTO cases FROM conv_cases c;
  total := array_length(cases, 1);
  FOR iteration IN 1..(warmups + samples) LOOP
    FOR k IN 0..total - 1 LOOP
      item := cases[((k + iteration) % total) + 1];
      started := clock_timestamp();
      EXECUTE item.query INTO ignored;
      IF iteration > warmups THEN
        INSERT INTO conv_samples VALUES (item.label, extract(epoch FROM clock_timestamp() - started) * 1000);
      END IF;
    END LOOP;
  END LOOP;
END $$;

-- The reader returns one row without reading an engine, so the cost is request handling.
CREATE FUNCTION data_proxy.prof_read_in(jsonb)
RETURNS TABLE(id bigint, flag boolean) LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog AS 'SELECT 1::bigint, true';
CREATE FOREIGN TABLE public.prof_in_fdw(id bigint, flag boolean)
SERVER prof_server OPTIONS (read_function 'data_proxy.prof_read_in');
CREATE TABLE in_samples(size int, ms float8, planned float8);

DO $$
DECLARE
  samples int := current_setting('prof.samples')::int;
  warmups int := current_setting('prof.warmups')::int;
  sizes int[] := ARRAY[1, 100, 1000, 10000, 100000];
  size int;
  started timestamptz;
  plan_started timestamptz;
  planned float8;
  query text;
  ignored bigint;
BEGIN
  FOR iteration IN 1..(warmups + samples) LOOP
    FOREACH size IN ARRAY sizes LOOP
      query := format('SELECT count(*) FROM public.prof_in_fdw WHERE id = ANY (ARRAY(SELECT generate_series(1, %s)::bigint))', size);
      -- A subselect array is not a constant list. Use a literal array for the real packet.
      query := format('SELECT count(*) FROM public.prof_in_fdw WHERE id = ANY (%L::bigint[])',
        (SELECT '{' || string_agg(g::text, ',') || '}' FROM generate_series(1, size) g));
      started := clock_timestamp();
      EXECUTE query INTO ignored;
      IF iteration > warmups THEN
        INSERT INTO in_samples VALUES (size, extract(epoch FROM clock_timestamp() - started) * 1000, NULL);
      END IF;
      IF ignored <> 1 THEN RAISE EXCEPTION 'IN list changed the result: %', ignored; END IF;
    END LOOP;
  END LOOP;
END $$;

SELECT json_build_object(
  'conversion', (SELECT json_agg(row_to_json(c) ORDER BY ord) FROM (
    SELECT s.label, c.ord, count(*) AS n,
      round(min(ms)::numeric, 2) AS min_ms,
      round(percentile_cont(0.5) WITHIN GROUP (ORDER BY ms)::numeric, 2) AS median_ms,
      round(percentile_cont(0.95) WITHIN GROUP (ORDER BY ms)::numeric, 2) AS p95_ms,
      round(max(ms)::numeric, 2) AS max_ms,
      round(stddev_samp(ms)::numeric, 2) AS stddev_ms
    FROM conv_samples s JOIN conv_cases c USING (label) GROUP BY s.label, c.ord) c),
  'in_list', (SELECT json_agg(row_to_json(c) ORDER BY size) FROM (
    SELECT size, count(*) AS n,
      round(min(ms)::numeric, 2) AS min_ms,
      round(percentile_cont(0.5) WITHIN GROUP (ORDER BY ms)::numeric, 2) AS median_ms,
      round(percentile_cont(0.95) WITHIN GROUP (ORDER BY ms)::numeric, 2) AS p95_ms,
      round(max(ms)::numeric, 2) AS max_ms
    FROM in_samples GROUP BY size) c))::text;
