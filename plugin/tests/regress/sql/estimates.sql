\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages=warning;
CREATE SERVER plugin_estimates FOREIGN DATA WRAPPER pg_data_proxy;
CREATE FOREIGN TABLE default__plugin.estimates(id bigint,flag boolean,name text,amount numeric,payload jsonb,stamp timestamp)
SERVER plugin_estimates OPTIONS(read_function 'data_proxy.read_plugin',aggregate_function 'data_proxy.agg_plugin',ordering 'true',aggregation 'true');
GRANT SELECT ON default__plugin.estimates TO "user";

-- Establish genuinely different authorized row counts before poisoning the readers.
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

-- These exact production signatures must remain untouched by ordinary EXPLAIN.
CREATE OR REPLACE FUNCTION data_proxy.read_plugin(request jsonb)
RETURNS TABLE(id bigint,flag boolean,name text,amount numeric,payload text,stamp timestamp)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=pg_catalog AS $$
BEGIN RAISE EXCEPTION 'scan reader executed during EXPLAIN'; END $$;
CREATE OR REPLACE FUNCTION data_proxy.agg_plugin(request jsonb)
RETURNS TABLE(result text[]) LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=pg_catalog AS $$
BEGIN RAISE EXCEPTION 'aggregate reader executed during EXPLAIN'; END $$;

-- Compare every node's public estimates and costs, not request-dependent values.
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

-- Store a baseline from the current public configuration under the request role.
CREATE FUNCTION plugin_test.capture_estimates() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  UPDATE plugin_test.estimate_queries SET signature=plugin_test.estimate_signature(query);
END
$$;

-- Require identical planning for all identities that share the SQL statement.
CREATE FUNCTION plugin_test.assert_estimates() RETURNS void LANGUAGE plpgsql AS $$
DECLARE row record; actual jsonb;
BEGIN
  FOR row IN SELECT * FROM plugin_test.estimate_queries LOOP
    actual:=plugin_test.estimate_signature(row.query);
    IF actual IS DISTINCT FROM row.signature THEN RAISE EXCEPTION 'private planning difference for %: % versus %',row.query,actual,row.signature; END IF;
  END LOOP;
END
$$;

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

-- Publishing new data cannot influence a data-independent estimate or its costs.
SELECT dblink_connect('estimate_publisher','dbname=pg_data_proxy_regress host=127.0.0.1 port='||current_setting('port')||' user=test password=test');
SELECT dblink_exec('estimate_publisher','DO $publish$ BEGIN PERFORM plugin_test.publish_next(); END $publish$');
SELECT dblink_disconnect('estimate_publisher');
SELECT plugin_test.authenticate('all');
SET ROLE dp_api;
SELECT plugin_test.assert_estimates();
DEALLOCATE private_estimate;
RESET plan_cache_mode;
RESET ROLE;
DROP FOREIGN TABLE default__plugin.estimates;
DROP SERVER plugin_estimates;
\o
SELECT 'pg_data_proxy estimate privacy passed';
