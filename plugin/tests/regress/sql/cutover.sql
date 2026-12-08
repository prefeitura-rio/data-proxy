\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages = warning;
\getenv fixtures PLUGIN_FIXTURES
\ir :fixtures/foreign_tables.sql
GRANT SELECT ON default__plugin.cutover, default__plugin.cutover_merged TO "user";
SELECT plugin_test.authenticate('all');
SET request.headers = '{"x-ducklake-filter":"{\"limit\":1}"}';
SET ROLE dp_api;
DO $$
DECLARE n bigint; ids bigint[]; payload_type text; plan jsonb;
BEGIN
  SELECT count(*) INTO n FROM default__plugin.cutover;
  IF n <> 8 THEN RAISE EXCEPTION 'single-source scan lost rows: %', n; END IF;
  SELECT array_agg(id) INTO ids FROM (SELECT id FROM default__plugin.cutover WHERE id BETWEEN 1 AND 4 ORDER BY id DESC LIMIT 2) t;
  IF ids IS DISTINCT FROM ARRAY[4,3]::bigint[] THEN RAISE EXCEPTION 'SQL filter/order/limit changed'; END IF;
  SELECT pg_typeof(payload)::text INTO payload_type FROM default__plugin.cutover WHERE id=1;
  IF payload_type <> 'jsonb' OR (SELECT payload->>'text' FROM default__plugin.cutover WHERE id=1) <> 'á' THEN
    RAISE EXCEPTION 'JSON boundary changed';
  END IF;
  EXECUTE 'EXPLAIN (FORMAT JSON) SELECT count(*) FROM default__plugin.cutover' INTO plan;
  IF NOT jsonb_path_exists(plan, '$.** ? (@."pg_data_proxy aggregation" == "DuckDB; complete groups")') THEN
    RAISE EXCEPTION 'single-source aggregation did not push';
  END IF;
END $$;
RESET ROLE;
UPDATE data_proxy.state SET state='{"partitions":{"remainder":{"selection":{"type":"remainder","column":"id","start":1,"end":4}}}}' WHERE table_name='p.default__plugin.rows';
SET ROLE dp_api;
DO $$
DECLARE actual jsonb; expected jsonb; plan jsonb;
BEGIN
  SELECT jsonb_agg(to_jsonb(t)) INTO actual FROM (SELECT * FROM default__plugin.cutover_merged ORDER BY id NULLS LAST) t;
  SELECT jsonb_agg(to_jsonb(t)) INTO expected FROM (SELECT * FROM plugin_test.reference ORDER BY id NULLS LAST) t;
  IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION 'fallback merge lost or duplicated rows'; END IF;
  SELECT jsonb_agg(to_jsonb(t)) INTO actual FROM (SELECT flag,count(*),min(id),max(id) FROM default__plugin.cutover_merged WHERE id>0 GROUP BY flag ORDER BY flag NULLS LAST) t;
  SELECT jsonb_agg(to_jsonb(t)) INTO expected FROM (SELECT flag,count(*),min(id),max(id) FROM plugin_test.reference WHERE id>0 GROUP BY flag ORDER BY flag NULLS LAST) t;
  IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION 'local fallback aggregate changed'; END IF;
  EXECUTE 'EXPLAIN (FORMAT JSON) SELECT count(*) FROM default__plugin.cutover_merged' INTO plan;
  IF NOT jsonb_path_exists(plan, '$.** ? (@."Node Type" == "Aggregate")') THEN
    RAISE EXCEPTION 'fallback aggregation must remain local';
  END IF;
END $$;
RESET ROLE;
SELECT plugin_test.authenticate('restricted');
SET ROLE dp_api;
DO $$ BEGIN
  IF (SELECT count(*) FROM default__plugin.cutover_merged) <> 1 THEN RAISE EXCEPTION 'fallback policy escaped'; END IF;
END $$;
RESET ROLE;
SELECT plugin_test.authenticate('denied');
SET ROLE dp_api;
DO $$ BEGIN
  IF (SELECT count(*) FROM default__plugin.cutover_merged) <> 0 THEN RAISE EXCEPTION 'fallback denied policy escaped'; END IF;
END $$;
RESET ROLE;
DO $$ BEGIN
  IF EXISTS (SELECT FROM pg_proc p JOIN pg_namespace n ON n.oid=p.pronamespace WHERE n.nspname='default__plugin' AND p.proname IN ('agg','hll','cutover_fn','cutover_merged_fn')) THEN
    RAISE EXCEPTION 'legacy RPC remains exposed';
  END IF;
END $$;
UPDATE data_proxy.state SET state='{"strategy":"full","signature":"plugin-fixture"}' WHERE table_name='p.default__plugin.rows';
SELECT plugin_test.authenticate('all');
SET request.headers = '{}';
DROP FOREIGN TABLE default__plugin.cutover, default__plugin.cutover_merged;
DROP SERVER data_proxy;
\o
SELECT 'pg_data_proxy coordinated cutover passed';
