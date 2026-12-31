setup
{
 SELECT duckdb.raw_query('LOAD ducklake; ATTACH ''ducklake:ducklake_catalog'' AS cancel_writer (DATA_PATH ''s3://test-bucket/plugin/'',METADATA_SCHEMA ''default__plugin''); CREATE TABLE cancel_writer.stream_cancel_rows AS SELECT i::BIGINT id,repeat(''x'',512) label FROM range(5000) t(i)');
 SELECT data_proxy.publish('default__plugin','stream_cancel',jsonb_build_object(
  'source','p.default__plugin.stream_cancel_rows','scope','default.plugin.rows','claim','app.claim_sub',
  'settings',jsonb_build_object('data_path','s3://test-bucket/plugin/'),'rls',jsonb_build_array(),
  'columns',jsonb_build_array(jsonb_build_object('name','id','type','bigint','source_type','BIGINT'),
                            jsonb_build_object('name','label','type','text','source_type','VARCHAR')),
  'backends',jsonb_build_array(jsonb_build_object('backend','duckdb','source','ducklake','coverage','synced'))));
 INSERT INTO data_proxy.state VALUES ('p.default__plugin.stream_cancel_rows',jsonb_build_object('strategy','full','signature','cancel-stream'));
}

teardown
{
 DROP FOREIGN TABLE default__plugin.stream_cancel;
 DELETE FROM data_proxy.meta WHERE table_name='stream_cancel';
 DELETE FROM data_proxy.state WHERE table_name='p.default__plugin.stream_cancel_rows';
 SELECT duckdb.raw_query('DROP TABLE cancel_writer.stream_cancel_rows');
}

session scan_session
setup { SET client_min_messages=warning; SET application_name='streaming-isolation-scan'; SELECT plugin_test.authenticate('all'); }
step first_batch
{
 BEGIN;
 DECLARE stream_cancel NO SCROLL CURSOR FOR SELECT id, CASE WHEN id=1024 THEN pg_advisory_lock(76549123) END AS barrier FROM default__plugin.stream_cancel;
 DO $$ DECLARE c refcursor := 'stream_cancel'; item record; BEGIN
  FOR i IN 0..1023 LOOP
   FETCH NEXT FROM c INTO item;
   IF item.id IS DISTINCT FROM i THEN RAISE EXCEPTION 'first streaming batch mismatch at %',i; END IF;
  END LOOP;
 END $$;
}
step later_fetch { FETCH FORWARD ALL FROM stream_cancel; }
step recover
{
 ROLLBACK;
 DO $$ BEGIN
  IF (SELECT count(*) FROM default__plugin.stream_cancel WHERE id<3) <> 3 THEN
   RAISE EXCEPTION 'stream unusable after cancellation';
  END IF;
 END $$;
}

session controller
step hold { DO $$ BEGIN PERFORM pg_advisory_lock(76549123); END $$; }
step cancel_fetch
{
 DO $$ DECLARE target integer; BEGIN
  SELECT pid INTO target FROM pg_stat_activity WHERE application_name='streaming-isolation-scan'
   AND state='active' AND wait_event='advisory';
  IF target IS NULL THEN RAISE EXCEPTION 'second streaming batch did not reach its barrier'; END IF;
  IF NOT pg_cancel_backend(target) THEN RAISE EXCEPTION 'could not cancel streaming fetch'; END IF;
 END $$;
}
step delivered { }

permutation hold first_batch later_fetch cancel_fetch delivered recover
