\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages = warning;

CREATE FUNCTION plugin_test.compose(regclass) RETURNS text
AS '$libdir/pg_data_proxy', 'pg_data_proxy_compose_query' LANGUAGE C STABLE STRICT;
REVOKE ALL ON FUNCTION plugin_test.compose(regclass) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION plugin_test.compose(regclass) TO "user";
CREATE SERVER compose_api FOREIGN DATA WRAPPER pg_data_proxy;
CREATE FOREIGN TABLE default__plugin.compose_input(id bigint, name text)
SERVER compose_api OPTIONS (backends 'duckdb:ducklake');
GRANT SELECT ON default__plugin.compose_input TO "user";
INSERT INTO data_proxy.meta
(schema_name, table_name, source_table, scope_path, claim_setting, data_path, column_names, rls_mappings)
VALUES ('default__plugin', 'compose_input', 'p.default__plugin.rows', 'default.plugin.rows', 'app.claim_sub',
's3://test-bucket/plugin/', ARRAY['id','name'],
'[{"col":"id","ut":"id","ty":"BIGINT","grp":null}]');

CREATE FUNCTION plugin_test.composed_ids() RETURNS text LANGUAGE plpgsql AS $$
DECLARE query text; ids text;
BEGIN
  query := plugin_test.compose('default__plugin.compose_input');
  IF query IS NULL THEN RETURN ''; END IF;
  EXECUTE format($q$SELECT coalesce(string_agg(r['id']::text, ',' ORDER BY r['id']::bigint), '')
    FROM duckdb.query(%L) r$q$, query) INTO ids;
  RETURN ids;
END $$;
SELECT data_proxy.attach_ducklake('default__plugin', 's3://test-bucket/plugin/');
SELECT plugin_test.authenticate('restricted');
DO $$ BEGIN
  IF plugin_test.composed_ids() IS DISTINCT FROM '1' THEN RAISE EXCEPTION 'restricted policy did not filter'; END IF;
END $$;
SELECT plugin_test.authenticate('denied');
DO $$ BEGIN
  IF plugin_test.compose('default__plugin.compose_input') IS NOT NULL THEN RAISE EXCEPTION 'no policy produced a query'; END IF;
END $$;
PREPARE composed_policy AS SELECT plugin_test.compose('default__plugin.compose_input');
DO $$
DECLARE restricted text; denied text; unrestricted text;
BEGIN
  PERFORM plugin_test.authenticate('restricted');
  EXECUTE 'EXECUTE composed_policy' INTO restricted;
  PERFORM plugin_test.authenticate('denied');
  EXECUTE 'EXECUTE composed_policy' INTO denied;
  PERFORM plugin_test.authenticate('all');
  EXECUTE 'EXECUTE composed_policy' INTO unrestricted;
  IF denied IS NOT NULL OR restricted IS NULL OR unrestricted IS NULL OR restricted = unrestricted THEN
    RAISE EXCEPTION 'prepared caller policy leaked';
  END IF;
END $$;
DEALLOCATE composed_policy;
\echo ok - the composer applies execution-time policy and emits no query for a denied subject

SELECT plugin_test.authenticate('all');
SELECT set_config('request.headers', jsonb_build_object('x-ducklake-snapshot',
  (SELECT id::text FROM plugin_test.snapshots WHERE name = 'first'))::text, false);
DO $$ BEGIN
  IF plugin_test.composed_ids() IS DISTINCT FROM '1,2,3' THEN RAISE EXCEPTION 'snapshot did not pin the source'; END IF;
END $$;
SET request.headers = '{}';
UPDATE data_proxy.state SET state = '{"strategy":"partitioned","signature":"compose","partitions":{"p":{"selection":{"type":"range","column":"id","lower":1,"upper":3}}}}'
WHERE table_name = 'p.default__plugin.rows';
DO $$ BEGIN
  IF plugin_test.composed_ids() IS DISTINCT FROM '1,2' THEN RAISE EXCEPTION 'include slice did not filter'; END IF;
END $$;
UPDATE data_proxy.state SET state = '{"strategy":"full","signature":"plugin-fixture"}' WHERE table_name = 'p.default__plugin.rows';
ALTER FOREIGN TABLE default__plugin.compose_input OPTIONS (SET backends 'duckdb:ducklake,missing_backend');
UPDATE data_proxy.meta SET backends = '[{"backend":"duckdb","source":"ducklake"},{"backend":"missing_backend"}]'
WHERE table_name = 'compose_input';
DELETE FROM data_proxy.state WHERE table_name = 'p.default__plugin.rows';
SELECT set_config('request.headers', jsonb_build_object('x-ducklake-snapshot',
  (SELECT id::text FROM plugin_test.snapshots WHERE name = 'first'))::text, false);
DO $$ BEGIN
  IF plugin_test.composed_ids() IS DISTINCT FROM '1,2,3' THEN RAISE EXCEPTION 'fallback overrode snapshot'; END IF;
END $$;
SET request.headers = '{}';
DO $$ BEGIN
  BEGIN
    PERFORM plugin_test.compose('default__plugin.compose_input');
    RAISE EXCEPTION 'unavailable source returned a partial answer';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;
END $$;
ALTER FOREIGN TABLE default__plugin.compose_input OPTIONS (SET backends 'duckdb:ducklake');
UPDATE data_proxy.meta SET backends = '[{"backend":"duckdb","source":"ducklake"}]' WHERE table_name = 'compose_input';
INSERT INTO data_proxy.state VALUES ('p.default__plugin.rows', '{"strategy":"full","signature":"plugin-fixture"}');
\echo ok - the composer pins snapshots and applies published selections

SELECT plugin_test.authenticate('restricted');
SET ROLE dp_api;
DO $$ BEGIN
  PERFORM plugin_test.compose('default__plugin.compose_input');
  IF current_user <> 'dp_api' THEN RAISE EXCEPTION 'caller not restored'; END IF;
  BEGIN
    PERFORM plugin_test.compose('plugin_test.reference');
    RAISE EXCEPTION 'unknown table was accepted';
  EXCEPTION WHEN insufficient_privilege THEN
    IF current_user <> 'dp_api' THEN RAISE EXCEPTION 'caller not restored after access error'; END IF;
  END;
END $$;
RESET ROLE;
\echo ok - the composer reads access as the extension owner and restores the request role

DROP FUNCTION plugin_test.composed_ids();
DROP FUNCTION plugin_test.compose(regclass);
DELETE FROM data_proxy.meta WHERE table_name = 'compose_input';
DROP FOREIGN TABLE default__plugin.compose_input;
DROP SERVER compose_api;
\o
SELECT 'pg_data_proxy plain composer passed';
