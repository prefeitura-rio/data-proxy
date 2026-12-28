\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages=warning;
SELECT plugin_test.publish('shared_rpc_input');
SELECT plugin_test.authenticate('all');
SET request.headers='{"x-data-proxy-schema":"default__plugin"}';
DO $$ DECLARE snapshot bigint; BEGIN
  snapshot := api.current_snapshot();
  IF snapshot IS NULL OR snapshot < 1 THEN RAISE EXCEPTION 'shared snapshot did not resolve the DuckLake catalog'; END IF;
END $$;
\echo ok - the shared snapshot resolves the routed schema
SELECT plugin_test.authenticate('restricted');
SET rbac.permissions='{read_api,read_ducklake}';
DO $$ DECLARE start_id bigint; row record; seen integer:=0; BEGIN
  SELECT id INTO start_id FROM plugin_test.snapshots WHERE name='first';
  FOR row IN SELECT * FROM api.changes('shared_rpc_input',start_id) LOOP
    seen:=seen+1;
    IF row.data ->> 'id' IS DISTINCT FROM '1' THEN RAISE EXCEPTION 'change feed escaped policy: %',row; END IF;
  END LOOP;
  IF seen=0 THEN RAISE EXCEPTION 'change fixture produced no historical rows'; END IF;
END $$;
\echo ok - shared changes filter each historical row through the current policy
SET request.headers='{"x-data-proxy-schema":"other__secret"}';
DO $$ BEGIN
  BEGIN PERFORM api.current_snapshot(); RAISE EXCEPTION 'forged schema succeeded';
  EXCEPTION WHEN SQLSTATE 'PT403' THEN NULL; END;
END $$;
\echo ok - a forged routing header cannot expand token reach
SELECT plugin_test.authenticate('all');
INSERT INTO config.connections(name,type) VALUES('test','bigquery') ON CONFLICT DO NOTHING;
INSERT INTO config.schemas(project,short_name,connection) VALUES('default','plugin','test') ON CONFLICT DO NOTHING;
INSERT INTO config.tables(name,schema) VALUES('p.default__plugin.shared_rpc_input','default__plugin');
UPDATE data_proxy.meta SET source_table='p.default__plugin.shared_rpc_input',
  backends='[{"backend":"duckdb","source":"ducklake","reference":"rows"}]'
WHERE schema_name='default__plugin' AND table_name='shared_rpc_input';
SET rbac.permissions='{read_files}';
DO $$ DECLARE files bigint; BEGIN
  SELECT count(*) INTO files FROM api.files('default__plugin','p.default__plugin.shared_rpc_input');
  IF files=0 THEN RAISE EXCEPTION 'file listing omitted published Parquet files'; END IF;
  IF to_regprocedure('default__plugin.files(text)') IS NOT NULL THEN RAISE EXCEPTION 'file listing generated a schema helper'; END IF;
END $$;
SET rbac.permissions='{read_api}';
DO $$ BEGIN
  BEGIN PERFORM api.files('default__plugin','p.default__plugin.shared_rpc_input'); RAISE EXCEPTION 'unprivileged file listing succeeded';
  EXCEPTION WHEN insufficient_privilege THEN NULL; END;
END $$;
SET rbac.permissions='{read_files}';
UPDATE config.schemas SET encrypted=true WHERE name='default__plugin';
DO $$ BEGIN
  BEGIN PERFORM api.files('default__plugin','p.default__plugin.shared_rpc_input'); RAISE EXCEPTION 'encrypted file listing succeeded';
  EXCEPTION WHEN SQLSTATE 'PT409' THEN NULL; END;
END $$;
UPDATE config.schemas SET encrypted=false WHERE name='default__plugin';
DELETE FROM config.tables WHERE name='p.default__plugin.shared_rpc_input';
\echo ok - shared file listing checks permissions and encryption without schema helpers
RESET request.headers;
DROP FOREIGN TABLE default__plugin.shared_rpc_input;
DELETE FROM data_proxy.meta WHERE table_name='shared_rpc_input';
\o
SELECT 'pg_data_proxy shared RPCs passed';
