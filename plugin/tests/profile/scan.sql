-- Profile equivalent scan paths in one backend. Diagnostic only, never part of the gate.
-- Expect psql variable :samples and prof.warmups. Every path reads the same DuckDB rows.
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
SET client_min_messages = warning;
SELECT set_config('prof.samples', :'samples', false) AS ignored \gset
SELECT set_config('prof.warmups', :'warmups', false) AS ignored \gset
CREATE EXTENSION pg_duckdb;
CREATE EXTENSION pg_data_proxy;
CREATE SERVER prof_server FOREIGN DATA WRAPPER pg_data_proxy;

\o /dev/null
SELECT duckdb.raw_query($duck$
  CREATE TABLE prof_narrow AS
    SELECT i::BIGINT AS id, i % 2 = 0 AS flag FROM range(50000) t(i);
  CREATE TABLE prof_wide AS
    SELECT i::BIGINT AS id, i % 2 = 0 AS flag, 'name-' || i AS name,
      CAST(i % 100000 AS DECIMAL(10,2)) / 100 AS amount,
      TIMESTAMP '2026-01-01 00:00:00' + to_seconds(i) AS stamp,
      '{"k":[' || i || ',null],"s":"v"}' AS payload
    FROM range(50000) t(i);
$duck$);
\o

CREATE FUNCTION data_proxy.prof_read_narrow(jsonb)
RETURNS TABLE(id bigint, flag boolean) LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog AS $$
BEGIN
  RETURN QUERY SELECT r['id']::bigint, r['flag']::boolean
  FROM duckdb.query('SELECT id, flag FROM prof_narrow') r;
END $$;
CREATE FUNCTION data_proxy.prof_read_wide(jsonb)
RETURNS TABLE(id bigint, flag boolean, name text, amount numeric, stamp timestamp, payload text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
BEGIN
  RETURN QUERY SELECT r['id']::bigint, r['flag']::boolean, r['name']::text, r['amount']::numeric,
    r['stamp']::timestamp, r['payload']::text
  FROM duckdb.query('SELECT id, flag, name, amount, stamp, payload FROM prof_wide') r;
END $$;
CREATE VIEW public.prof_narrow_view AS SELECT * FROM data_proxy.prof_read_narrow('{}'::jsonb);
CREATE VIEW public.prof_wide_view AS
  SELECT id, flag, name, amount, stamp, payload::jsonb AS payload FROM data_proxy.prof_read_wide('{}'::jsonb);
CREATE FOREIGN TABLE public.prof_narrow_fdw(id bigint, flag boolean)
SERVER prof_server OPTIONS (read_function 'data_proxy.prof_read_narrow');
CREATE FOREIGN TABLE public.prof_wide_fdw(id bigint, flag boolean, name text, amount numeric, stamp timestamp, payload jsonb)
SERVER prof_server OPTIONS (read_function 'data_proxy.prof_read_wide');

CREATE TABLE prof_cases(shape text, label text, query text, ord int);
CREATE TABLE prof_samples(shape text, label text, iteration int, ms float8, checksum text);

-- Every path computes the same aggregate. The first two fields prove equal rows.
INSERT INTO prof_cases
SELECT shape, label, format($q$SELECT count(*)::text || ':' || sum(id)::text || '|' || %s FROM %s$q$,
  CASE shape WHEN 'narrow' THEN $e$'-'$e$
    ELSE $e$sum(length(name))::text || ':' || sum(amount)::text || ':' || max(stamp)::text || ':' || sum(length(payload::jsonb::text))::text$e$ END,
  source), ord
FROM (VALUES
  ('narrow', 'reader', 'data_proxy.prof_read_narrow(''{}''::jsonb)', 2),
  ('narrow', 'view', 'public.prof_narrow_view', 3),
  ('narrow', 'fdw', 'public.prof_narrow_fdw', 4),
  ('wide', 'reader', 'data_proxy.prof_read_wide(''{}''::jsonb)', 2),
  ('wide', 'view', 'public.prof_wide_view', 3),
  ('wide', 'fdw', 'public.prof_wide_fdw', 4)) AS v(shape, label, source, ord);
-- The engine-only lower bound runs the same aggregate inside DuckDB without row transfer.
INSERT INTO prof_cases VALUES
  ('narrow', 'engine', $q$SELECT r['c']::text || '|-' FROM duckdb.query('SELECT count(*)::VARCHAR || '':'' || sum(id)::VARCHAR AS c FROM prof_narrow') r$q$, 1),
  ('wide', 'engine', $q$SELECT r['c']::text || '|-' FROM duckdb.query('SELECT count(*)::VARCHAR || '':'' || sum(id)::VARCHAR AS c FROM prof_wide') r$q$, 1);

-- Rotate the case order for every iteration, so no case always follows the same neighbor.
DO $$
DECLARE
  samples int := current_setting('prof.samples')::int;
  warmups int := current_setting('prof.warmups')::int;
  current_shape text;
  cases prof_cases[];
  item prof_cases;
  started timestamptz;
  result text;
  count int;
BEGIN
  FOR iteration IN 1..(warmups + samples) LOOP
    FOREACH current_shape IN ARRAY ARRAY['narrow', 'wide'] LOOP
      SELECT array_agg(c ORDER BY c.ord) INTO cases FROM prof_cases c WHERE c.shape = current_shape;
      count := array_length(cases, 1);
      FOR k IN 0..count - 1 LOOP
        item := cases[((k + iteration) % count) + 1];
        started := clock_timestamp();
        EXECUTE item.query INTO result;
        IF iteration > warmups THEN
          INSERT INTO prof_samples VALUES (current_shape, item.label, iteration - warmups,
            extract(epoch FROM clock_timestamp() - started) * 1000, result);
        END IF;
      END LOOP;
    END LOOP;
  END LOOP;
END $$;

-- Report one row per case. Rows agree when the count and id sum match the engine reference.
\o
SELECT json_build_object(
  'samples', (SELECT count(*) FROM prof_samples WHERE label = 'fdw' AND shape = 'narrow'),
  'cases', (SELECT json_agg(row_to_json(c) ORDER BY shape, ord) FROM (
    SELECT s.shape, s.label, c.ord, count(*) AS n,
      round(min(ms)::numeric, 2) AS min_ms,
      round(percentile_cont(0.5) WITHIN GROUP (ORDER BY ms)::numeric, 2) AS median_ms,
      round(percentile_cont(0.95) WITHIN GROUP (ORDER BY ms)::numeric, 2) AS p95_ms,
      round(max(ms)::numeric, 2) AS max_ms,
      round(stddev_samp(ms)::numeric, 2) AS stddev_ms,
      count(DISTINCT split_part(checksum, '|', 1)) AS distinct_prefixes,
      min(split_part(checksum, '|', 1)) AS prefix,
      min(checksum) AS checksum,
      count(DISTINCT checksum) AS distinct_checksums
    FROM prof_samples s JOIN prof_cases c USING (shape, label) GROUP BY s.shape, s.label, c.ord) c))::text;
