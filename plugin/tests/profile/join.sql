-- Measure joins and embeds over foreign tables in one backend. Diagnostic only.
-- Expect psql variables :samples and :warmups.
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
SET client_min_messages = warning;
SET track_functions = 'all';
SELECT set_config('prof.samples', :'samples', false) AS ignored \gset
SELECT set_config('prof.warmups', :'warmups', false) AS ignored \gset
CREATE EXTENSION pg_duckdb;
CREATE EXTENSION pg_data_proxy;
CREATE SERVER prof_server FOREIGN DATA WRAPPER pg_data_proxy;

\o /dev/null
SELECT duckdb.raw_query($duck$
  CREATE TABLE jp AS SELECT i::BIGINT AS id, 'parent-' || i AS name FROM range(300) t(i);
  CREATE TABLE jc AS SELECT (i + 100000)::BIGINT AS id, (i % 2500)::BIGINT AS parent_id, 'child-' || i AS label FROM range(10000) t(i);
$duck$);
\o
CREATE TABLE ref_parent AS SELECT i::bigint AS id, 'parent-' || i AS name FROM generate_series(0, 299) i;
CREATE TABLE ref_child AS SELECT (i + 100000)::bigint AS id, (i % 2500)::bigint AS parent_id, 'child-' || i AS label FROM generate_series(0, 9999) i;
CREATE INDEX ON ref_child(parent_id);
ANALYZE ref_parent; ANALYZE ref_child;

CREATE FUNCTION data_proxy.jp_read(jsonb) RETURNS TABLE(id bigint, name text) LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog AS $$ BEGIN
  RETURN QUERY SELECT r['id']::bigint, r['name']::text FROM duckdb.query('SELECT id, name FROM jp') r; END $$;
CREATE FUNCTION data_proxy.jc_read(jsonb) RETURNS TABLE(id bigint, parent_id bigint, label text) LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog AS $$ BEGIN
  RETURN QUERY SELECT r['id']::bigint, r['parent_id']::bigint, r['label']::text FROM duckdb.query('SELECT id, parent_id, label FROM jc') r; END $$;
CREATE FOREIGN TABLE public.fdw_parent(id bigint, name text) SERVER prof_server OPTIONS (read_function 'data_proxy.jp_read');
CREATE FOREIGN TABLE public.fdw_child(id bigint, parent_id bigint, label text) SERVER prof_server OPTIONS (read_function 'data_proxy.jc_read');

-- Each plan constrains the planner. Every shape reads %1$s as parent and %2$s as child.
CREATE TABLE prof_plans(plan text, settings text, ord int);
INSERT INTO prof_plans VALUES
  ('planner', '', 1),
  ('hash', 'enable_nestloop=off,enable_mergejoin=off', 2),
  ('merge', 'enable_nestloop=off,enable_hashjoin=off', 3),
  -- A bare nested loop calls the child reader once per parent row. Use a smaller outer side for it.
  ('nested_bare', 'enable_hashjoin=off,enable_mergejoin=off,enable_material=off', 4),
  ('nested_material', 'enable_hashjoin=off,enable_mergejoin=off', 5);
CREATE TABLE prof_shapes(shape text, query text);
INSERT INTO prof_shapes VALUES
  ('join', 'SELECT count(*), sum(c.id), sum(length(p.name)) FROM %1$s p JOIN %2$s c ON c.parent_id = p.id'),
  ('embed', 'SELECT count(*), sum(e.n) FROM %1$s p LEFT JOIN LATERAL (SELECT count(*) AS n FROM %2$s c WHERE c.parent_id = p.id) e ON true');
CREATE TABLE prof_samples(source text, shape text, plan text, iteration int, ms float8, parent_calls bigint, child_calls bigint, result text);

CREATE FUNCTION prof_calls(name regprocedure) RETURNS bigint LANGUAGE sql AS
$$ SELECT coalesce(pg_stat_get_xact_function_calls($1::oid), 0) $$;

DO $$
DECLARE
  samples int := current_setting('prof.samples')::int;
  warmups int := current_setting('prof.warmups')::int;
  sources text[] := ARRAY['fdw', 'plain'];
  item record;
  source text;
  setting text;
  started timestamptz;
  before_parent bigint;
  before_child bigint;
  result text;
  rotated int;
BEGIN
  FOR iteration IN 1..(warmups + samples) LOOP
    FOR item IN SELECT s.shape, s.query, p.plan, p.settings, p.ord FROM prof_shapes s CROSS JOIN prof_plans p
      ORDER BY (p.ord + iteration) % 5, s.shape LOOP
      FOREACH source IN ARRAY sources LOOP
        FOREACH setting IN ARRAY string_to_array(item.settings, ',') LOOP
          IF setting <> '' THEN EXECUTE format('SET LOCAL %s = %s', split_part(setting, '=', 1), split_part(setting, '=', 2)); END IF;
        END LOOP;
        before_parent := prof_calls('data_proxy.jp_read(jsonb)'::regprocedure);
        before_child := prof_calls('data_proxy.jc_read(jsonb)'::regprocedure);
        started := clock_timestamp();
        EXECUTE format(item.query, CASE source WHEN 'fdw' THEN 'public.fdw_parent' ELSE 'ref_parent' END,
          CASE source WHEN 'fdw' THEN 'public.fdw_child' ELSE 'ref_child' END) INTO result;
        IF iteration > warmups THEN
          INSERT INTO prof_samples VALUES (source, item.shape, item.plan, iteration - warmups,
            extract(epoch FROM clock_timestamp() - started) * 1000,
            prof_calls('data_proxy.jp_read(jsonb)'::regprocedure) - before_parent,
            prof_calls('data_proxy.jc_read(jsonb)'::regprocedure) - before_child, result);
        END IF;
        RESET enable_nestloop; RESET enable_hashjoin; RESET enable_mergejoin; RESET enable_material;
      END LOOP;
    END LOOP;
  END LOOP;
END $$;

SELECT json_build_object(
  'samples', (SELECT max(iteration) FROM prof_samples),
  'cases', (SELECT json_agg(row_to_json(c) ORDER BY shape, plan, source) FROM (
    SELECT source, shape, plan, count(*) AS n,
      round(min(ms)::numeric, 2) AS min_ms,
      round(percentile_cont(0.5) WITHIN GROUP (ORDER BY ms)::numeric, 2) AS median_ms,
      round(percentile_cont(0.95) WITHIN GROUP (ORDER BY ms)::numeric, 2) AS p95_ms,
      round(max(ms)::numeric, 2) AS max_ms,
      min(parent_calls) AS parent_calls_min, max(parent_calls) AS parent_calls_max,
      min(child_calls) AS child_calls_min, max(child_calls) AS child_calls_max,
      count(DISTINCT result) AS distinct_results, min(result) AS result
    FROM prof_samples GROUP BY source, shape, plan) c))::text;
