\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on

-- =============================================================================
-- estimates: EXPLAIN reveals nothing private, and publication changes no estimate.
--
-- Proves, for 9 queries (scan, filter, order, count, 2 group-bys, a join, a prepared plan):
--   * The plan (node types, row estimates, startup and total costs) is the same for every
--     identity: all, restricted, denied, a role without read permission, another project,
--     a wildcard project, another schema scope, and an invalid snapshot header.
--   * Both readers are poisoned to fail on execution, and EXPLAIN still works, so planning
--     never runs a reader.
--   * The public `rows` option (25, then 5000) changes the plan for all identities equally.
--   * Publishing a new row changes neither the estimate nor the cost.
--
-- Needs:  the application fixture. The test replaces data_proxy.read_plugin and agg_plugin
--         with failing stubs, so it runs after the tests that need the real readers.
-- Output: each `ok - ...` line in expected/estimates.out is one passed group of checks.
-- =============================================================================

-- Silence query output. \echo labels still print, because \echo ignores \o.
\o /dev/null
SET client_min_messages=warning;

-- ==== Fixture =================================================================
CREATE SERVER plugin_estimates FOREIGN DATA WRAPPER pg_data_proxy;
CREATE FOREIGN TABLE default__plugin.estimates(id bigint,flag boolean,name text,amount numeric,payload jsonb,stamp timestamp)
SERVER plugin_estimates OPTIONS(read_function 'data_proxy.read_plugin',aggregate_function 'data_proxy.agg_plugin',ordering 'true',aggregation 'true');
GRANT SELECT ON default__plugin.estimates TO "user";

-- Establish genuinely different authorized row counts (7, 1, 0) before poisoning the readers.
SELECT set_config('request.headers',jsonb_build_object('x-ducklake-snapshot',(SELECT id::text FROM plugin_test.snapshots WHERE name='second'))::text,false);
SELECT plugin_test.authenticate('all');
SET ROLE dp_api;
DO $$ BEGIN IF (SELECT count(*) FROM default__plugin.estimates)<>7 THEN RAISE EXCEPTION 'unrestricted fixture must expose seven rows'; END IF; END $$;
RESET ROLE;
SELECT plugin_test.authenticate('restricted');
SET ROLE dp_api;
DO $$ BEGIN IF (SELECT count(*) FROM default__plugin.estimates)<>1 THEN RAISE EXCEPTION 'restricted fixture must expose one row'; END IF; END $$;
RESET ROLE;
SELECT plugin_test.authenticate('denied');
SET ROLE dp_api;
DO $$ BEGIN IF (SELECT count(*) FROM default__plugin.estimates)<>0 THEN RAISE EXCEPTION 'denied fixture must expose no rows'; END IF; END $$;
RESET ROLE;

\echo ok - the fixture exposes 7 rows to all, 1 to restricted and 0 to denied

-- Poison the readers: these exact production signatures must stay untouched by EXPLAIN.
CREATE OR REPLACE FUNCTION data_proxy.read_plugin(request jsonb)
RETURNS TABLE(id bigint,flag boolean,name text,amount numeric,payload text,stamp timestamp)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=pg_catalog AS $$
BEGIN RAISE EXCEPTION 'scan reader executed during EXPLAIN'; END $$;
CREATE OR REPLACE FUNCTION data_proxy.agg_plugin(request jsonb)
RETURNS TABLE(result text[]) LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=pg_catalog AS $$
BEGIN RAISE EXCEPTION 'aggregate reader executed during EXPLAIN'; END $$;

-- Helper: the plan signature of a query: node type, rows, startup cost and total cost of every node.
CREATE FUNCTION plugin_test.estimate_signature(query text) RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE plan jsonb; signature jsonb;
BEGIN
  EXECUTE 'EXPLAIN (FORMAT JSON) '||query INTO plan;
  SELECT jsonb_agg(jsonb_build_array(node->>'Node Type',node->'Plan Rows',node->'Startup Cost',node->'Total Cost'))
  INTO signature FROM jsonb_path_query(plan,'$.** ? (@."Node Type" != null)') node;
  IF signature IS NULL THEN RAISE EXCEPTION 'missing plan metrics: %',plan; END IF;
  RETURN signature;
END
$$;
CREATE TABLE plugin_test.estimate_queries(query text PRIMARY KEY,signature jsonb);
GRANT SELECT,INSERT,UPDATE,TRUNCATE ON plugin_test.estimate_queries TO "user";

-- Helper: store the baseline signature of every query under the current identity.
CREATE FUNCTION plugin_test.capture_estimates() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  UPDATE plugin_test.estimate_queries SET signature=plugin_test.estimate_signature(query);
END
$$;

-- Helper: require the stored signature from the current identity, for every query.
CREATE FUNCTION plugin_test.assert_estimates() RETURNS void LANGUAGE plpgsql AS $$
DECLARE row record; actual jsonb;
BEGIN
  FOR row IN SELECT * FROM plugin_test.estimate_queries LOOP
    actual:=plugin_test.estimate_signature(row.query);
    IF actual IS DISTINCT FROM row.signature THEN RAISE EXCEPTION 'private planning difference for %: % versus %',row.query,actual,row.signature; END IF;
  END LOOP;
END
$$;


-- ==== Check: the same plan for every identity =================================
SELECT plugin_test.authenticate('all');
SET ROLE dp_api;
SET plan_cache_mode=force_generic_plan;
PREPARE private_estimate(bigint) AS SELECT id FROM default__plugin.estimates WHERE id>$1;
INSERT INTO plugin_test.estimate_queries(query) VALUES
  ('SELECT * FROM default__plugin.estimates'),
  ('SELECT id FROM default__plugin.estimates WHERE id>1'),
  ('SELECT id FROM default__plugin.estimates WHERE id>1 AND length(name)>0'),
  ('SELECT id FROM default__plugin.estimates ORDER BY id DESC NULLS LAST'),
  ('SELECT count(*) FROM default__plugin.estimates'),
  ('SELECT flag,count(*) FROM default__plugin.estimates GROUP BY flag'),
  ('SELECT id,sum(id) FROM default__plugin.estimates GROUP BY id'),
  ('SELECT e.id FROM default__plugin.estimates e JOIN plugin_test.reference r USING(id)'),
  ('EXECUTE private_estimate(1)');
SELECT plugin_test.capture_estimates();
DO $$
DECLARE plan jsonb;
BEGIN
  EXECUTE 'EXPLAIN (FORMAT JSON) SELECT * FROM default__plugin.estimates' INTO plan;
  IF (plan->0->'Plan'->>'Plan Rows')::numeric<>1000 THEN RAISE EXCEPTION 'default public estimate changed: %',plan; END IF;
END
$$;
RESET ROLE;
\echo ok - the baseline plan of 9 queries is captured for subject all, with a public estimate of 1000 rows
SELECT plugin_test.authenticate('restricted');
SET request.jwt.claims='{"sub":"restricted","role":"dp_api"}';
SET ROLE dp_api;
SELECT plugin_test.assert_estimates();
RESET ROLE;
SELECT plugin_test.authenticate('denied');
SET request.jwt.claims='{"sub":"denied","role":"dp_api"}';
SET ROLE dp_api;
SELECT plugin_test.assert_estimates();
RESET ROLE;
SELECT plugin_test.authenticate('all','dp_policy');
SET ROLE dp_policy;
SELECT plugin_test.assert_estimates();
RESET ROLE;
SELECT plugin_test.authenticate('all','dp_api','other',',*,');
SET ROLE dp_api;
SELECT plugin_test.assert_estimates();
RESET ROLE;
SELECT plugin_test.authenticate('all','dp_api','default',',default__other,');
SET ROLE dp_api;
SELECT plugin_test.assert_estimates();
RESET ROLE;
SELECT plugin_test.authenticate('all');
SET request.headers='{"x-ducklake-snapshot":"not-a-number"}';
SET ROLE dp_api;
SELECT plugin_test.assert_estimates();
RESET ROLE;
SET request.headers='{}';
\echo ok - the plans are identical for restricted, denied, dp_policy, another project, a wildcard project, another schema scope and an invalid snapshot header

-- ==== Check: the public rows option ===========================================
-- Public option changes affect identities equally, including prepared plans.
ALTER FOREIGN TABLE default__plugin.estimates OPTIONS(ADD rows '25');
SET ROLE dp_api;
SELECT plugin_test.capture_estimates();
DO $$ DECLARE plan jsonb; BEGIN
  EXECUTE 'EXPLAIN (FORMAT JSON) SELECT * FROM default__plugin.estimates' INTO plan;
  IF (plan->0->'Plan'->>'Plan Rows')::numeric<>25 THEN RAISE EXCEPTION 'public rows option ignored'; END IF;
END $$;
RESET ROLE;
SELECT plugin_test.authenticate('restricted');
SET ROLE dp_api;
SELECT plugin_test.assert_estimates();
RESET ROLE;
SELECT plugin_test.authenticate('denied');
SET ROLE dp_api;
SELECT plugin_test.assert_estimates();
RESET ROLE;
\echo ok - rows 25 changes the plan to 25 rows for all, restricted and denied equally
ALTER FOREIGN TABLE default__plugin.estimates OPTIONS(SET rows '5000');
SELECT plugin_test.authenticate('all');
SET ROLE dp_api;
SELECT plugin_test.capture_estimates();
DO $$ DECLARE plan jsonb; BEGIN
  EXECUTE 'EXPLAIN (FORMAT JSON) SELECT * FROM default__plugin.estimates' INTO plan;
  IF (plan->0->'Plan'->>'Plan Rows')::numeric<>5000 THEN RAISE EXCEPTION 'large public rows option changed'; END IF;
END $$;
RESET ROLE;
SELECT plugin_test.authenticate('denied');
SET ROLE dp_api;
SELECT plugin_test.assert_estimates();
RESET ROLE;

\echo ok - rows 5000 changes the plan to 5000 rows, also for denied

-- ==== Check: publication ======================================================
-- Publishing new data cannot influence a data-independent estimate or its costs.
SELECT dblink_connect('estimate_publisher','dbname=pg_data_proxy_regress host=127.0.0.1 port='||current_setting('port')||' user=test password=test');
SELECT dblink_exec('estimate_publisher','DO $publish$ BEGIN PERFORM plugin_test.publish_row_5(); END $publish$');
SELECT dblink_disconnect('estimate_publisher');
SELECT plugin_test.authenticate('all');
SET ROLE dp_api;
SELECT plugin_test.assert_estimates();
\echo ok - publishing a row changes neither the estimates nor the costs
DEALLOCATE private_estimate;
RESET plan_cache_mode;
RESET ROLE;

-- ==== Cleanup =================================================================
DROP FOREIGN TABLE default__plugin.estimates;
DROP SERVER plugin_estimates;
\o
SELECT 'pg_data_proxy estimate privacy passed';
