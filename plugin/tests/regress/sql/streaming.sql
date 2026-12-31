\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages = warning;
SELECT duckdb.raw_query($q$LOAD httpfs; LOAD postgres_scanner; LOAD ducklake;
ATTACH 'ducklake:ducklake_catalog' AS stream_writer (DATA_PATH 's3://test-bucket/plugin/', METADATA_SCHEMA 'default__plugin');
CREATE TABLE stream_writer.stream_rows AS SELECT i::BIGINT id, 'row-' || i::VARCHAR label FROM range(5000) t(i)$q$);
SELECT data_proxy.publish('default__plugin','streaming','{
  "source": "p.default__plugin.stream_rows",
  "scope": "default.plugin.rows",
  "claim": "app.claim_sub",
  "settings": {
    "data_path": "s3://test-bucket/plugin/"
  },
  "rls": [],
  "columns": [
    {
      "name": "id",
      "type": "bigint",
      "source_type": "BIGINT"
    },
    {
      "name": "label",
      "type": "text",
      "source_type": "VARCHAR"
    }
  ],
  "backends": [
    {
      "backend": "duckdb",
      "source": "ducklake",
      "coverage": "synced"
    }
  ]
}');
INSERT INTO data_proxy.state VALUES ('p.default__plugin.stream_rows','{"strategy":"full","signature":"stream"}');
SELECT plugin_test.authenticate('all');
DO $$ DECLARE plan jsonb; fetched bigint; BEGIN
  EXECUTE 'EXPLAIN (ANALYZE, COSTS OFF, FORMAT JSON) SELECT * FROM default__plugin.streaming WHERE length(label)>0 LIMIT 10' INTO plan;
  fetched := (plan #>> '{0,Plan,Plans,0,pg_data_proxy backend duckdb rows}')::bigint;
  IF fetched IS DISTINCT FROM 1024 THEN RAISE EXCEPTION 'early limit fetched % rows instead of one batch',fetched; END IF;
END$$;
BEGIN;
DO $$ DECLARE n bigint; BEGIN
 SELECT id INTO n FROM default__plugin.streaming WHERE length(label)>0 LIMIT 1;
 IF n IS DISTINCT FROM 0::bigint THEN RAISE EXCEPTION 'early close returned the wrong row'; END IF;
END $$;
SELECT count(*) FROM duckdb.query('SELECT 1 AS id') r;
ROLLBACK;
BEGIN;
DECLARE stream_read NO SCROLL CURSOR FOR SELECT * FROM default__plugin.streaming;
DO $$ DECLARE c refcursor := 'stream_read'; item record; BEGIN
 FOR i IN 0..1499 LOOP
  FETCH NEXT FROM c INTO item;
  IF item.id IS DISTINCT FROM i THEN RAISE EXCEPTION 'cursor batch mismatch at %',i; END IF;
 END LOOP;
END$$;
DO $$ DECLARE c refcursor := 'stream_read'; item record; i bigint := 1500; BEGIN
 LOOP
  FETCH NEXT FROM c INTO item; EXIT WHEN NOT FOUND;
  IF item.id IS DISTINCT FROM i THEN RAISE EXCEPTION 'cursor remainder mismatch at %',i; END IF;
  i := i+1;
 END LOOP;
 IF i<>5000 THEN RAISE EXCEPTION 'cursor lost rows: %',i; END IF;
END$$;
COMMIT;
DO $$ BEGIN
 IF EXISTS(SELECT FROM pg_cursors WHERE statement LIKE '%duckdb.query%') THEN RAISE EXCEPTION 'backend portal leaked'; END IF;
END$$;
CREATE FUNCTION plugin_test.stream_bound() RETURNS bigint LANGUAGE plpgsql STABLE AS $$
DECLARE bound bigint;
BEGIN
 SELECT r['bound']::bigint INTO bound FROM duckdb.query('SELECT 0::BIGINT AS bound') r;
 RETURN bound;
END $$;
PREPARE bound_scan AS SELECT count(*) FROM default__plugin.streaming WHERE id>=plugin_test.stream_bound();
EXECUTE bound_scan;
BEGIN;
DECLARE bound_read NO SCROLL CURSOR FOR SELECT * FROM default__plugin.streaming;
DO $$ DECLARE c refcursor := 'bound_read'; item record; n bigint; BEGIN
 FETCH NEXT FROM c INTO item;
 EXECUTE 'EXECUTE bound_scan' INTO n;
 IF n<>5000 THEN RAISE EXCEPTION 'bound expression lost rows: %',n; END IF;
 FETCH NEXT FROM c INTO item;
 IF item.id IS DISTINCT FROM 1::bigint THEN RAISE EXCEPTION 'bound expression changed the open cursor'; END IF;
END $$;
COMMIT;
DEALLOCATE bound_scan;
DROP FUNCTION plugin_test.stream_bound();
ALTER FOREIGN TABLE default__plugin.streaming ADD COLUMN discarded text;
ALTER FOREIGN TABLE default__plugin.streaming DROP COLUMN discarded;
SET work_mem='64kB';
SET enable_hashjoin=off;
SET enable_mergejoin=off;
SET enable_material=off;
DO $$ DECLARE n bigint; BEGIN
 SELECT count(*) INTO n FROM (SELECT a.id FROM default__plugin.streaming a JOIN default__plugin.streaming b USING(id) LIMIT 3) t;
 IF n<>3 THEN RAISE EXCEPTION 'overlapping scans returned % rows',n; END IF;
 IF EXISTS(SELECT * FROM (
  SELECT a.id,a.label,b.id inner_id FROM default__plugin.streaming a
  CROSS JOIN LATERAL (SELECT id FROM default__plugin.streaming WHERE id=a.id OFFSET 0) b LIMIT 3
 ) actual EXCEPT SELECT i,'row-'||i::text,i FROM generate_series(0::bigint,2) i) THEN RAISE EXCEPTION 'lateral scan differs'; END IF;
 IF EXISTS(SELECT * FROM (
  SELECT a.i,b.id FROM generate_series(1::bigint,3) a(i)
  CROSS JOIN LATERAL (SELECT id FROM default__plugin.streaming WHERE id>=a.i AND length(label)>0 LIMIT 1) b
 ) actual EXCEPT SELECT i,i FROM generate_series(1::bigint,3) i) THEN RAISE EXCEPTION 'partial rescan differs'; END IF;
END$$;
RESET enable_hashjoin;
RESET enable_mergejoin;
RESET enable_material;
RESET work_mem;
SELECT duckdb.raw_query($q$CREATE TABLE stream_writer.stream_numbers AS SELECT i::BIGINT id,i::VARCHAR value FROM range(5000) t(i);
CREATE TABLE stream_writer.stream_bad AS SELECT 5000::BIGINT id,'bad'::VARCHAR value$q$);
INSERT INTO data_proxy.backends(name,handler,enabled,capabilities)
SELECT 'stream_late',handler,enabled,capabilities FROM data_proxy.backends WHERE name='duckdb';
SELECT data_proxy.publish('default__plugin','streaming_late','{
  "source": "p.default__plugin.stream_numbers",
  "scope": "default.plugin.rows",
  "claim": "app.claim_sub",
  "settings": {
    "data_path": "s3://test-bucket/plugin/"
  },
  "rls": [],
  "columns": [
    {
      "name": "id",
      "type": "bigint",
      "source_type": "BIGINT"
    },
    {
      "name": "value",
      "type": "bigint",
      "source_type": "VARCHAR"
    }
  ],
  "backends": [
    {
      "backend": "duckdb",
      "source": "ducklake",
      "coverage": "synced"
    },
    {
      "backend": "stream_late",
      "source": "ducklake",
      "reference": "stream_bad"
    }
  ]
}');
INSERT INTO data_proxy.state VALUES ('p.default__plugin.stream_numbers',
  '{"strategy":"partitioned","signature":"stream-late","partitions":{"p":{"selection":{"type":"range","column":"id","lower":0,"upper":5000}}}}');
BEGIN;
DECLARE late_read NO SCROLL CURSOR FOR SELECT * FROM default__plugin.streaming_late;
DO $$ DECLARE c refcursor := 'late_read'; item record; BEGIN
 FETCH NEXT FROM c INTO item;
 IF item.id IS DISTINCT FROM 0::bigint OR item.value IS DISTINCT FROM 0::bigint THEN RAISE EXCEPTION 'first backend did not stream'; END IF;
END$$;
\set VERBOSITY sqlstate
\set ON_ERROR_STOP off
FETCH ALL FROM late_read;
\set observed :SQLSTATE
\set ON_ERROR_STOP on
ROLLBACK;
SELECT :'observed' = '22P02' AS late_failed \gset
\if :late_failed
\else
 DO $$ BEGIN RAISE EXCEPTION 'late conversion error did not abort the fetch'; END $$;
\endif
\set VERBOSITY default
DROP FOREIGN TABLE default__plugin.streaming_late;
DELETE FROM data_proxy.meta WHERE table_name='streaming_late';
DELETE FROM data_proxy.state WHERE table_name='p.default__plugin.stream_numbers';
DELETE FROM data_proxy.backends WHERE name='stream_late';
BEGIN;
DECLARE user_query_limit NO SCROLL CURSOR FOR SELECT * FROM default__plugin.streaming;
DO $$ DECLARE c refcursor := 'user_query_limit'; item record; BEGIN FETCH NEXT FROM c INTO item; END $$;
\set VERBOSITY sqlstate
\set ON_ERROR_STOP off
SELECT count(*) FROM duckdb.query('SELECT 1 AS id') r;
\set observed :SQLSTATE
\set ON_ERROR_STOP on
ROLLBACK;
SELECT :'observed' = 'XX000' AS user_query_failed \gset
\if :user_query_failed
\else
 DO $$ BEGIN RAISE EXCEPTION 'unrelated DuckDB query did not fail during streaming'; END $$;
\endif
\set VERBOSITY default
DO $$ BEGIN
 IF (SELECT count(*) FROM default__plugin.streaming) <> 5000 THEN RAISE EXCEPTION 'stream failed after rollback'; END IF;
END $$;
SELECT duckdb.raw_query('LOAD ducklake; ATTACH IF NOT EXISTS ''ducklake:ducklake_catalog'' AS stream_cleanup (DATA_PATH ''s3://test-bucket/plugin/'',METADATA_SCHEMA ''default__plugin''); DROP TABLE
  stream_cleanup.stream_numbers; DROP TABLE stream_cleanup.stream_bad');
BEGIN;
DECLARE private_stream NO SCROLL CURSOR FOR SELECT * FROM default__plugin.streaming;
DO $$ DECLARE c refcursor := 'private_stream'; row record; n integer:=0; BEGIN
 FETCH NEXT FROM c INTO row;
 IF EXISTS(SELECT FROM pg_cursors WHERE statement LIKE 'SELECT %FROM duckdb.query(%') THEN
  RAISE EXCEPTION 'an internal DuckDB portal exposes its SQL';
 END IF;
 LOOP
  FETCH NEXT FROM c INTO row; EXIT WHEN NOT FOUND; n:=n+1;
 END LOOP;
 IF n<>4999 THEN RAISE EXCEPTION 'private cursor lost rows: %',n; END IF;
END $$;
COMMIT;
CREATE FUNCTION backends.stream_sql(request jsonb) RETURNS SETOF record LANGUAGE SQL STABLE AS $q$
 SELECT i::bigint AS id, 'row-'||i::text AS label FROM generate_series(0,4999) i
 WHERE request->'policy'='{"all":true}'::jsonb
$q$;
SELECT backends.register('stream_sql','backends.stream_sql(jsonb)','{}');
SELECT data_proxy.publish('default__plugin','stream_sql','{
  "source": "p.default__plugin.stream_sql_rows",
  "scope": "default.plugin.rows",
  "claim": "app.claim_sub",
  "rls": [],
  "columns": [
    {
      "name": "id",
      "type": "bigint", "source_type": "BIGINT"
    },
    {
      "name": "label",
      "type": "text", "source_type": "VARCHAR"
    }
  ],
  "backends": [
    {
      "backend": "stream_sql"
    }
  ]
}');
DO $$ DECLARE plan jsonb; actual bigint[]; BEGIN
 EXECUTE 'EXPLAIN (ANALYZE, COSTS OFF, FORMAT JSON) SELECT * FROM default__plugin.stream_sql WHERE length(label)>0 LIMIT 10' INTO plan;
 IF (plan #>> '{0,Plan,Plans,0,pg_data_proxy backend stream_sql rows}')::bigint IS DISTINCT FROM 1024 THEN
  RAISE EXCEPTION 'SQL handler materialized beyond one batch: %',plan;
 END IF;
 SELECT array_agg(id) INTO actual FROM default__plugin.stream_sql;
 IF actual IS DISTINCT FROM ARRAY(SELECT generate_series(0::bigint,4999)) THEN RAISE EXCEPTION 'SQL stream changed rows'; END IF;
END $$;
DROP FOREIGN TABLE default__plugin.stream_sql;
DELETE FROM data_proxy.meta WHERE table_name='stream_sql';
DELETE FROM data_proxy.backends WHERE name='stream_sql';
DROP FUNCTION backends.stream_sql(jsonb);
DROP FOREIGN TABLE default__plugin.streaming;
DELETE FROM data_proxy.meta WHERE table_name='streaming';
DELETE FROM data_proxy.state WHERE table_name='p.default__plugin.stream_rows';
SELECT duckdb.raw_query('DROP TABLE stream_writer.stream_rows');
\o
SELECT 'pg_data_proxy streaming passed';
