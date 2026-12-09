\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on

-- =============================================================================
-- counterexamples: each guard fails when its bug comes back (negative controls).
--
-- A guard test is only useful when it fails for the bug it guards. This test breaks the
-- system on purpose, requires the guard to fire, then restores the system.
--
--   1. Estimate privacy. A planner estimate must never equal a private row count.
--      Check: with rows '7' (equal to the count for subject all) the guard raises PZ001.
--   2. Complete groups. An aggregate must not truncate its groups at 1000.
--      Check: with an aggregate reader that adds LIMIT 1000, the guard raises PZ002
--      for 2100 groups. With the real reader, the guard passes.
--
-- Needs:  the application fixture, with 2100 groups published (ids 10001 to 12100).
-- Output: each `ok - ...` line in expected/counterexamples.out is one passed check.
--         `ERROR:  PZ001` and `ERROR:  PZ002` are the expected firing of the two guards.
-- =============================================================================

-- Silence query output. \echo labels still print, because \echo ignores \o.
\o /dev/null
SET client_min_messages=warning;

-- ==== Fixture =================================================================
CREATE SERVER plugin_counterexamples FOREIGN DATA WRAPPER pg_data_proxy;
CREATE FOREIGN TABLE default__plugin.counterexamples(id bigint,flag boolean,name text,amount numeric,payload jsonb,stamp timestamp)
SERVER plugin_counterexamples OPTIONS(read_function 'data_proxy.read_plugin',aggregate_function 'data_proxy.agg_plugin',aggregation 'true',rows '1000');
GRANT SELECT ON default__plugin.counterexamples TO "user";

-- Helper (the guard of control 1): the count of authorized rows is execution data,
-- never a planner estimate. Raises PZ001 when the estimate leaks the count.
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

-- ==== Control 1: the estimate never equals a private count ====================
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
\echo ok - subjects all, restricted and denied (7, 1 and 0 rows) plan 1000 rows

-- Negative control: the guard must reject an estimate equal to a private count.
-- This simulates the bad estimate, not a historical plugin binary.
ALTER FOREIGN TABLE default__plugin.counterexamples OPTIONS(SET rows '7');
SELECT plugin_test.authenticate('all');
SET ROLE dp_api;
\set VERBOSITY sqlstate
\set ON_ERROR_STOP off
\echo expect SQLSTATE PZ001: with rows 7 the estimate equals the private count of 7:
SELECT plugin_test.counterexample_estimate(7);
\set ON_ERROR_STOP on
RESET ROLE;
ALTER FOREIGN TABLE default__plugin.counterexamples OPTIONS(SET rows '1000');
SET ROLE dp_api;
SELECT plugin_test.counterexample_estimate(7);
RESET ROLE;
\echo ok - with rows 1000 restored, the guard passes again
SET request.headers='{}';

-- ==== Control 2: an aggregate never truncates its groups ======================


-- Helper (the guard of control 2): the fixture holds 2100 distinct groups, more than the
-- row cap of 1000. Raises PZ002 when the groups are truncated.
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
\echo expect SQLSTATE PZ002: an aggregate reader that adds LIMIT 1000 truncates the 2100 groups:
SELECT plugin_test.counterexample_groups();
\set ON_ERROR_STOP on
RESET ROLE;
DROP FUNCTION data_proxy.agg_plugin(jsonb);
ALTER FUNCTION data_proxy.counterexample_complete(jsonb) RENAME TO agg_plugin;
SET ROLE dp_api;
SELECT plugin_test.counterexample_groups();
RESET ROLE;
\echo ok - with the real aggregate reader restored, 2100 groups come back complete

-- ==== Cleanup =================================================================
DROP FOREIGN TABLE default__plugin.counterexamples;
DROP SERVER plugin_counterexamples;
DROP FUNCTION plugin_test.counterexample_estimate(bigint),plugin_test.counterexample_groups();
\set VERBOSITY default
\o
SELECT 'pg_data_proxy counterexamples passed';
