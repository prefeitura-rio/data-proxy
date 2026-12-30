setup
{
 SELECT duckdb.raw_query('LOAD ducklake; ATTACH ''ducklake:ducklake_catalog'' AS registry_writer (DATA_PATH ''s3://test-bucket/plugin/'',METADATA_SCHEMA ''default__plugin''); CREATE TABLE registry_writer.registry_rows AS SELECT i::BIGINT id FROM range(5000) t(i)');
 INSERT INTO data_proxy.backends(name,handler,protocol,enabled,capabilities,options)
 SELECT n.name,b.handler,b.protocol,b.enabled,b.capabilities,b.options
 FROM data_proxy.backends b CROSS JOIN unnest(ARRAY['snapshot_first','snapshot_second']) n(name) WHERE b.name='duckdb';
 SELECT data_proxy.publish('default__plugin','registry_snapshot',jsonb_build_object(
  'source','p.default__plugin.registry_rows','scope','default.plugin.rows','claim','app.claim_sub',
  'settings',jsonb_build_object('data_path','s3://test-bucket/plugin/'),'rls',jsonb_build_array(),
  'columns',jsonb_build_array(jsonb_build_object('name','id','type','bigint','source_type','BIGINT')),
  'backends',jsonb_build_array(
   jsonb_build_object('backend','snapshot_first','source','ducklake','reference','registry_rows','coverage','synced'),
   jsonb_build_object('backend','snapshot_second','source','ducklake','reference','registry_rows'))));
 INSERT INTO data_proxy.state VALUES ('p.default__plugin.registry_rows',
  jsonb_build_object('partitions',jsonb_build_object('p',jsonb_build_object('selection',
   jsonb_build_object('type','range','column','id','lower',0,'upper',2000)))));
}

teardown
{
 UPDATE data_proxy.backends SET enabled=true WHERE name='snapshot_second';
 DROP FOREIGN TABLE default__plugin.registry_snapshot;
 DELETE FROM data_proxy.meta WHERE table_name='registry_snapshot';
 DELETE FROM data_proxy.state WHERE table_name='p.default__plugin.registry_rows';
 DELETE FROM data_proxy.backends WHERE name IN ('snapshot_first','snapshot_second');
 SELECT duckdb.raw_query('DROP TABLE registry_writer.registry_rows');
}

session reader
setup { SET client_min_messages=warning; SELECT plugin_test.authenticate('all'); }
step first_row
{
 BEGIN;
 DECLARE registry_read NO SCROLL CURSOR FOR SELECT * FROM default__plugin.registry_snapshot;
 DO $$ DECLARE c refcursor := 'registry_read'; row record; BEGIN
  FETCH NEXT FROM c INTO row;
  IF row.id<>0 THEN RAISE EXCEPTION 'wrong first row'; END IF;
 END $$;
}
step finish_snapshot
{
 DO $$ DECLARE c refcursor := 'registry_read'; row record; i integer:=1; BEGIN
  LOOP
   FETCH NEXT FROM c INTO row; EXIT WHEN NOT FOUND;
   IF row.id<>i THEN RAISE EXCEPTION 'snapshot row mismatch at %',i; END IF;
   i:=i+1;
  END LOOP;
  IF i<>5000 THEN RAISE EXCEPTION 'snapshot lost rows: %',i; END IF;
 END $$;
 COMMIT;
}
step new_scan { SELECT count(*) FROM default__plugin.registry_snapshot; }

session controller
step disable_second { UPDATE data_proxy.backends SET enabled=false WHERE name='snapshot_second'; }

permutation first_row disable_second finish_snapshot new_scan
