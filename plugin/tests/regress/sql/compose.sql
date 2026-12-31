\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages = warning;

CREATE SERVER compose_api FOREIGN DATA WRAPPER pg_data_proxy;
CREATE FOREIGN TABLE default__plugin.compose_input(id bigint, name text)
SERVER compose_api OPTIONS (backends 'duckdb:ducklake');
CREATE FOREIGN TABLE default__plugin.compose_unknown(id bigint)
SERVER compose_api OPTIONS (backends 'duckdb:ducklake');
GRANT SELECT ON default__plugin.compose_input, default__plugin.compose_unknown TO "user";
INSERT INTO data_proxy.meta
(schema_name, table_name, source_table, scope_path, claim_setting, settings, column_names, rls_mappings,backends)
VALUES ('default__plugin', 'compose_input', 'p.default__plugin.rows', 'default.plugin.rows', 'app.claim_sub',
'{"data_path":"s3://test-bucket/plugin/"}'::jsonb, ARRAY['id','name'],
'[{"col":"id","attr":"id","ty":"BIGINT","grp":null}]','[{"backend":"duckdb","source":"ducklake","coverage":"synced"}]');

CREATE FUNCTION plugin_test.composed_ids() RETURNS text LANGUAGE sql STABLE AS $$
  SELECT coalesce(string_agg(id::text,',' ORDER BY id),'') FROM default__plugin.compose_input
$$;
SELECT plugin_test.authenticate('restricted');
DO $$ BEGIN
  IF plugin_test.composed_ids() IS DISTINCT FROM '1' THEN RAISE EXCEPTION 'restricted policy did not filter'; END IF;
END $$;
SELECT plugin_test.authenticate('denied');
DO $$ BEGIN
  IF plugin_test.composed_ids() <> '' THEN RAISE EXCEPTION 'denied policy produced rows'; END IF;
END $$;
SET plan_cache_mode=force_generic_plan;
PREPARE composed_policy AS SELECT string_agg(id::text,',' ORDER BY id) FROM default__plugin.compose_input;
DO $$ DECLARE restricted text; denied text; unrestricted text; expected text; catalog text; BEGIN
  PERFORM plugin_test.authenticate('restricted');
  EXECUTE 'EXECUTE composed_policy' INTO restricted;
  PERFORM plugin_test.authenticate('denied');
  EXECUTE 'EXECUTE composed_policy' INTO denied;
  PERFORM plugin_test.authenticate('all');
  EXECUTE 'EXECUTE composed_policy' INTO unrestricted;
  SELECT r['name']::text INTO catalog FROM duckdb.query('SELECT database_name name FROM duckdb_databases() WHERE starts_with(database_name,''dl_default__plugin_'')') r;
  EXECUTE format('SELECT string_agg(r[''id'']::text,'','' ORDER BY r[''id'']::bigint) FROM duckdb.query(%L) r',
    format('SELECT id FROM %I.main.rows',catalog)) INTO expected;
  IF restricted IS DISTINCT FROM '1' OR denied IS NOT NULL OR unrestricted IS DISTINCT FROM expected THEN
    RAISE EXCEPTION 'prepared scan differs: restricted %, denied %, unrestricted %, source %',
      restricted,denied,unrestricted,expected;
  END IF;
END $$;
DEALLOCATE composed_policy;
RESET plan_cache_mode;
\echo ok - the composer applies execution-time policy through real scans and generic plans

SELECT plugin_test.authenticate('all');
UPDATE data_proxy.state SET state='{"strategy":"partitioned","signature":"compose","partitions":{"p":{"selection":{"type":"range","column":"id","lower":1,"upper":3}}}}'
WHERE table_name='p.default__plugin.rows';
DO $$ BEGIN
  IF plugin_test.composed_ids() IS DISTINCT FROM '1,2' THEN RAISE EXCEPTION 'include slice did not filter'; END IF;
END $$;
ALTER FOREIGN TABLE default__plugin.compose_input OPTIONS (SET backends 'duckdb:ducklake,missing_backend');
UPDATE data_proxy.meta SET backends='[{"backend":"duckdb","source":"ducklake","coverage":"synced"},{"backend":"missing_backend"}]'
WHERE table_name='compose_input';
DELETE FROM data_proxy.state WHERE table_name='p.default__plugin.rows';
DO $$ BEGIN
  BEGIN
    PERFORM plugin_test.composed_ids();
    RAISE EXCEPTION 'unavailable source returned a partial answer';
  EXCEPTION WHEN object_not_in_prerequisite_state THEN NULL;
  END;
END $$;
ALTER FOREIGN TABLE default__plugin.compose_input OPTIONS (SET backends 'duckdb:ducklake');
UPDATE data_proxy.meta SET backends='[{"backend":"duckdb","source":"ducklake","coverage":"synced"}]' WHERE table_name='compose_input';
INSERT INTO data_proxy.state VALUES ('p.default__plugin.rows','{"strategy":"full","signature":"plugin-fixture"}');
\echo ok - the composer applies generic coverage and published selections

SELECT plugin_test.authenticate('restricted');
SET ROLE dp_api;
DO $$ BEGIN
  IF plugin_test.composed_ids() IS DISTINCT FROM '1' OR current_user <> 'dp_api' THEN
    RAISE EXCEPTION 'scan changed access or retained the owner';
  END IF;
END $$;
-- The access error must start a separate statement, outside the prior DuckDB transaction.
DO $$ BEGIN
  BEGIN
    PERFORM count(*) FROM default__plugin.compose_unknown;
    RAISE EXCEPTION 'unpublished table was accepted';
  EXCEPTION WHEN insufficient_privilege THEN
    IF current_user <> 'dp_api' THEN RAISE EXCEPTION 'caller not restored after access error'; END IF;
  END;
END $$;
RESET ROLE;
\echo ok - scans resolve access as the extension owner and restore the request role
DROP FUNCTION plugin_test.composed_ids();
DELETE FROM data_proxy.meta WHERE table_name='compose_input';
DROP FOREIGN TABLE default__plugin.compose_input, default__plugin.compose_unknown;
DROP SERVER compose_api;
\o
SELECT 'pg_data_proxy plain composer passed';
