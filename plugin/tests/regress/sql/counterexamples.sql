\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages=warning;
CREATE SERVER plugin_counterexamples FOREIGN DATA WRAPPER pg_data_proxy;
CREATE FOREIGN TABLE default__plugin.counterexamples(id bigint,flag boolean,name text,amount numeric,payload jsonb,stamp timestamp)
SERVER plugin_counterexamples OPTIONS(read_function 'data_proxy.read_plugin',aggregate_function 'data_proxy.agg_plugin',aggregation 'true',rows '1000');
GRANT SELECT ON default__plugin.counterexamples TO "user";

-- An authorized row count is execution data, never a planner estimate.
CREATE FUNCTION plugin_test.counterexample_estimate(expected_count bigint) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE n bigint; plan jsonb;
BEGIN
  SELECT count(*) INTO n FROM default__plugin.counterexamples;
  IF n <> expected_count THEN RAISE EXCEPTION 'wrong authorized fixture: % instead of %',n,expected_count; END IF;
  EXECUTE 'EXPLAIN (FORMAT JSON) SELECT * FROM default__plugin.counterexamples' INTO plan;
  IF (plan->0->'Plan'->>'Plan Rows')::numeric <> 1000 THEN
    RAISE EXCEPTION 'private count leaked into the public estimate: %',plan USING ERRCODE='PZ001';
  END IF;
END $$;
SELECT set_config('request.headers',jsonb_build_object('x-ducklake-snapshot',(SELECT id::text FROM plugin_test.snapshots WHERE name='second'))::text,false);
SELECT plugin_test.authenticate('all');
SET ROLE dp_api;
SELECT plugin_test.counterexample_estimate(7);
RESET ROLE;
SELECT plugin_test.authenticate('restricted');
SET ROLE dp_api;
SELECT plugin_test.counterexample_estimate(1);
RESET ROLE;
SELECT plugin_test.authenticate('denied');
SET ROLE dp_api;
SELECT plugin_test.counterexample_estimate(0);
RESET ROLE;

-- Negative control: the assertion must reject an estimate equal to a private count.
-- This simulates the bad estimate, not a historical plugin binary.
ALTER FOREIGN TABLE default__plugin.counterexamples OPTIONS(SET rows '7');
SELECT plugin_test.authenticate('all');
SET ROLE dp_api;
\set VERBOSITY sqlstate
\set ON_ERROR_STOP off
SELECT plugin_test.counterexample_estimate(7);
\set ON_ERROR_STOP on
RESET ROLE;
ALTER FOREIGN TABLE default__plugin.counterexamples OPTIONS(SET rows '1000');
SET ROLE dp_api;
SELECT plugin_test.counterexample_estimate(7);
RESET ROLE;
SET request.headers='{}';

-- The existing fixture contains 2,100 distinct groups beyond the API row cap.
CREATE FUNCTION plugin_test.counterexample_groups() RETURNS void
LANGUAGE plpgsql AS $$
DECLARE n bigint; total numeric; plan jsonb;
BEGIN
  SELECT count(*),sum(g.n) INTO n,total FROM (
    SELECT flag,id,count(*) AS n FROM default__plugin.counterexamples
    WHERE id BETWEEN 10001 AND 12100 GROUP BY flag,id
  ) g;
  IF n <> 2100 OR total <> 2100 THEN
    RAISE EXCEPTION 'aggregate input truncated: % groups and % rows',n,total USING ERRCODE='PZ002';
  END IF;
  EXECUTE 'EXPLAIN (FORMAT JSON) SELECT flag,id,count(*) FROM default__plugin.counterexamples WHERE id BETWEEN 10001 AND 12100 GROUP BY flag,id' INTO plan;
  IF NOT jsonb_path_exists(plan,'$.** ? (@."pg_data_proxy aggregation" == "DuckDB; complete groups")') THEN
    RAISE EXCEPTION 'counterexample did not exercise aggregate pushdown';
  END IF;
END $$;

-- Negative control: reproduce the removed 1,000-group intermediate cap.
ALTER FUNCTION data_proxy.agg_plugin(jsonb) RENAME TO counterexample_complete;
CREATE FUNCTION data_proxy.agg_plugin(request jsonb) RETURNS TABLE(result text[])
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog AS $$
  SELECT * FROM data_proxy.counterexample_complete(request) LIMIT 1000
$$;
REVOKE ALL ON FUNCTION data_proxy.agg_plugin(jsonb) FROM public;
GRANT EXECUTE ON FUNCTION data_proxy.agg_plugin(jsonb) TO "user";
SET ROLE dp_api;
\set ON_ERROR_STOP off
SELECT plugin_test.counterexample_groups();
\set ON_ERROR_STOP on
RESET ROLE;
DROP FUNCTION data_proxy.agg_plugin(jsonb);
ALTER FUNCTION data_proxy.counterexample_complete(jsonb) RENAME TO agg_plugin;
SET ROLE dp_api;
SELECT plugin_test.counterexample_groups();
RESET ROLE;
DROP FOREIGN TABLE default__plugin.counterexamples;
DROP SERVER plugin_counterexamples;
DROP FUNCTION plugin_test.counterexample_estimate(bigint),plugin_test.counterexample_groups();
\set VERBOSITY default
\o
SELECT 'pg_data_proxy counterexamples passed';
