\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages = warning;
SELECT duckdb.raw_query($q$CREATE OR REPLACE MACRO proxy_fixture(catalog,ref) AS TABLE
  SELECT * FROM (VALUES (1::BIGINT,'one',true),(2::BIGINT,'two',false),(3::BIGINT,NULL,NULL)) rows(id,name,active)$q$);
INSERT INTO backends.duckdb__sources VALUES ('fixture','bigquery',
  'LOAD bigquery; CREATE OR REPLACE SECRET data_proxy_source_fixture (TYPE bigquery, ACCESS_TOKEN ''fixture-token'', SCOPE ''bq://connection/fixture'')',
  'proxy_fixture');
SELECT plugin_test.authenticate('all');
SELECT data_proxy.publish('default__plugin','composed_aggregate','{
  "source":"p.default__plugin.rows","scope":"default.plugin.rows","claim":"app.claim_sub",
  "settings":{"data_path":"s3://test-bucket/plugin/"},"rls":[],
  "columns":[{"name":"id","type":"bigint","source_type":"BIGINT"},{"name":"name","type":"text","source_type":"VARCHAR"},{"name":"active","type":"boolean","source_type":"BOOLEAN"}],
  "backends":[{"backend":"duckdb","source":"fixture","reference":"project.dataset.rows"}]}'::jsonb);
ALTER FOREIGN TABLE default__plugin.composed_aggregate OPTIONS(ADD unique_key 'id');
CREATE FUNCTION plugin_test.backend_ids(condition text) RETURNS text LANGUAGE plpgsql AS $$
DECLARE ids text; BEGIN
 EXECUTE 'SELECT string_agg(id::text,'','' ORDER BY id) FROM (SELECT id FROM default__plugin.composed_aggregate '
  ||condition||') r' INTO ids;
 RETURN ids;
END $$;
DO $$ DECLARE item record; actual text; BEGIN
 FOR item IN SELECT * FROM (VALUES
  ('eq','=','2'),('neq','<>','1,3'),('lt','<','1'),('lte','<=','1,2'),('gt','>','3'),('gte','>=','2,3'),
  ('distinct','IS DISTINCT FROM','1,3')
 ) cases(name,operator,expected) LOOP
  actual:=plugin_test.backend_ids('WHERE id '||item.operator||' 2');
  IF actual IS DISTINCT FROM item.expected THEN RAISE EXCEPTION 'predicate % differs: %',item.name,actual; END IF;
 END LOOP;
 IF plugin_test.backend_ids('WHERE name LIKE ''o%''') IS DISTINCT FROM '1'
  OR plugin_test.backend_ids('WHERE name ILIKE ''O%''') IS DISTINCT FROM '1'
  OR plugin_test.backend_ids('WHERE id=ANY(ARRAY[1,NULL,3]::bigint[])') IS DISTINCT FROM '1,3'
  OR plugin_test.backend_ids('WHERE id<>ALL(ARRAY[1,NULL]::bigint[])') IS NOT NULL
  OR plugin_test.backend_ids('WHERE active IS UNKNOWN') IS DISTINCT FROM '3'
  OR plugin_test.backend_ids('WHERE id IS NULL') IS NOT NULL
  OR plugin_test.backend_ids('WHERE id IS NOT NULL') IS DISTINCT FROM '1,2,3' THEN
  RAISE EXCEPTION 'pattern, array or NULL semantics differ';
 END IF;
 IF plugin_test.backend_ids('ORDER BY id DESC LIMIT 2') IS DISTINCT FROM '2,3'
  OR plugin_test.backend_ids('WHERE name=''x'''' OR true --''') IS NOT NULL THEN
  RAISE EXCEPTION 'top-N or literal semantics differ';
 END IF;
END $$;
\echo ok - foreign scans preserve scalar, pattern, array, NULL and top-N semantics
CREATE TEMP TABLE saved_backend_capabilities AS SELECT capabilities FROM data_proxy.backends WHERE name='duckdb';
UPDATE data_proxy.backends SET capabilities='{"aggregates":["count","sum","avg","min","max"]}' WHERE name='duckdb';
DO $$ DECLARE actual record; BEGIN
  SELECT count(*) AS n,sum(id) AS s,avg(id) AS a INTO actual FROM default__plugin.composed_aggregate;
  IF actual.n IS DISTINCT FROM 3::bigint OR actual.s IS DISTINCT FROM 6::numeric OR actual.a IS DISTINCT FROM 2::numeric THEN
    RAISE EXCEPTION 'DuckDB aggregate or exact average differs: %',actual;
  END IF;
END $$;
UPDATE data_proxy.backends SET capabilities=(SELECT capabilities FROM saved_backend_capabilities) WHERE name='duckdb';
DROP TABLE saved_backend_capabilities;
DROP FOREIGN TABLE default__plugin.composed_aggregate;
DELETE FROM data_proxy.meta WHERE table_name='composed_aggregate';
\echo ok - DuckDB aggregates through the upper scan and finalizes average in PostgreSQL
DROP FUNCTION plugin_test.backend_ids(text);
DELETE FROM backends.duckdb__sources WHERE name='fixture';
SELECT duckdb.raw_query('DROP MACRO proxy_fixture');
\o
SELECT 'pg_data_proxy backend composer passed';
