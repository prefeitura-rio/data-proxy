\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages = warning;
CREATE FUNCTION plugin_test.backend_query(jsonb) RETURNS text
AS '$libdir/pg_data_proxy_duckdb', 'pg_data_proxy_compose_backend_query' LANGUAGE C STABLE STRICT;
SELECT duckdb.raw_query($q$CREATE OR REPLACE MACRO proxy_fixture(catalog,ref) AS TABLE
  SELECT * FROM (VALUES (1::BIGINT,'one',true),(2::BIGINT,'two',false),(3::BIGINT,NULL,NULL)) rows(id,name,active)$q$);
INSERT INTO backends.duckdb__sources VALUES ('fixture','bigquery',
  'LOAD bigquery; CREATE OR REPLACE SECRET data_proxy_source_fixture (TYPE bigquery, ACCESS_TOKEN ''fixture-token'', SCOPE ''bq://connection/fixture'')',
  'proxy_fixture');
CREATE FUNCTION plugin_test.backend_ids(work jsonb) RETURNS text LANGUAGE plpgsql AS $$
DECLARE request jsonb; query text; ids text;
BEGIN
  request := '{"version":1,"operation":"scan","table":{"schema":"default__plugin","name":"rows"},
    "columns":[{"name":"id","type":"BIGINT"},{"name":"name","type":"VARCHAR"},{"name":"active","type":"BOOLEAN"}],
    "policy":{"all":true},"sources":[{"name":"fixture","reference":"project.dataset.rows","include":[{"type":"all"}],"exclude":[]}]}'::jsonb || work;
  query := plugin_test.backend_query(request);
  EXECUTE format($q$SELECT string_agg(r['id']::text,',' ORDER BY r['id']::bigint) FROM duckdb.query(%L) r$q$,query) INTO ids;
  RETURN ids;
END $$;
DO $$ DECLARE item record; actual text; BEGIN
  FOR item IN SELECT * FROM (VALUES
    ('eq','2','2'),('neq','2','1,3'),('lt','2','1'),('lte','2','1,2'),('gt','2','3'),('gte','2','2,3'),
    ('distinct','2','1,3'),('is_null',NULL,NULL),('is_not_null',NULL,'1,2,3')
  ) cases(operation, value, expected) LOOP
    actual := plugin_test.backend_ids(jsonb_build_object('predicates',jsonb_build_object('exact',jsonb_build_array(
      jsonb_build_object('column','id','type','bigint','op',item.operation,'value',item.value)))));
    IF actual IS DISTINCT FROM item.expected THEN RAISE EXCEPTION 'composed % differs: % / %',item.operation,actual,item.expected; END IF;
  END LOOP;
  IF plugin_test.backend_ids('{"predicates":{"exact":[{"column":"name","type":"text","op":"like","value":"o%"}]}}') IS DISTINCT FROM '1'
    OR plugin_test.backend_ids('{"predicates":{"exact":[{"column":"name","type":"text","op":"ilike","value":"O%"}]}}') IS DISTINCT FROM '1'
    OR plugin_test.backend_ids('{"predicates":{"exact":[{"column":"id","type":"bigint","op":"eq_any","value":["1",null,"3"]}]}}') IS DISTINCT FROM '1,3'
    OR plugin_test.backend_ids('{"predicates":{"exact":[{"column":"id","type":"bigint","op":"neq_all","value":["1",null]}]}}') IS NOT NULL
    OR plugin_test.backend_ids('{"predicates":{"exact":[{"column":"active","type":"boolean","op":"is_unknown","value":null}]}}') IS DISTINCT FROM '3' THEN
    RAISE EXCEPTION 'pattern, array or boolean semantics differ';
  END IF;
END $$;
\echo ok - composed exact predicates preserve scalar, pattern, array and NULL semantics
DO $$ DECLARE item record; actual text; BEGIN
 FOR item IN SELECT * FROM (VALUES
  ('adjacent','[{"type":"range","column":"id","lower":"1","upper":"2"},{"type":"range","column":"id","lower":"2","upper":"3"}]'::jsonb,'1,2'),
  ('non-adjacent','[{"type":"range","column":"id","lower":"1","upper":"2"},{"type":"range","column":"id","lower":"3","upper":"4"}]'::jsonb,'1,3'),
  ('overlapping','[{"type":"range","column":"id","lower":"1","upper":"3"},{"type":"range","column":"id","lower":"2","upper":"4"}]'::jsonb,'1,2,3'),
  ('unsorted','[{"type":"range","column":"id","lower":"2","upper":"3"},{"type":"range","column":"id","lower":"1","upper":"2"}]'::jsonb,'1,2'),
  ('empty','[{"type":"range","column":"id","lower":"1","upper":"1"},{"type":"range","column":"id","lower":"2","upper":"3"}]'::jsonb,'2'),
  ('reversed','[{"type":"range","column":"id","lower":"3","upper":"1"},{"type":"range","column":"id","lower":"1","upper":"4"}]'::jsonb,'1,2,3'),
  ('mixed columns','[{"type":"range","column":"id","lower":"1","upper":"2"},{"type":"range","column":"name","lower":"2","upper":"z"}]'::jsonb,'1,2'),
  ('remainder','[{"type":"remainder","column":"id","start":"2","end":"3"}]'::jsonb,'1,3')
 ) cases(label,selections,expected) LOOP
  actual:=plugin_test.backend_ids(jsonb_build_object('sources',jsonb_build_array(jsonb_build_object(
   'name','fixture','reference','project.dataset.rows','include',item.selections,'exclude',jsonb_build_array()))));
  IF actual IS DISTINCT FROM item.expected THEN RAISE EXCEPTION 'range % differs: % / %',item.label,actual,item.expected; END IF;
 END LOOP;
END$$;
DO $$ BEGIN
  IF plugin_test.backend_ids('{"order":[{"column":"id","descending":true,"nulls_first":false}],"limit":"2"}') IS DISTINCT FROM '2,3' THEN
    RAISE EXCEPTION 'composed top-N differs';
  END IF;
  IF plugin_test.backend_ids('{"predicates":{"exact":[{"column":"name","type":"text","op":"eq","value":"x'' OR true --"}]}}') IS NOT NULL THEN
    RAISE EXCEPTION 'literal injection widened predicate';
  END IF;
END $$;
\echo ok - a source scan applies top-N and keeps injected text literal
DO $$ BEGIN
  BEGIN
    PERFORM plugin_test.backend_query('{"version":1,"table":{"schema":"default__plugin","name":"rows"},
      "columns":[{"name":"id","type":"BIGINT"}],"policy":{"all":true},
      "sources":[{"name":"fixture","reference":"project.dataset.rows","include":[{"type":"all","unknown":true}],"exclude":[]}]}');
    RAISE EXCEPTION 'unknown selection keys succeeded';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;
END $$;
\echo ok - unknown selection keys fail instead of changing the source contract
SELECT plugin_test.authenticate('all');
SELECT data_proxy.publish('default__plugin','composed_aggregate','{
  "source":"p.default__plugin.rows","scope":"default.plugin.rows","claim":"app.claim_sub",
  "settings":{"data_path":"s3://test-bucket/plugin/"},"rls":[],
  "columns":[{"name":"id","type":"bigint","source_type":"BIGINT"},{"name":"name","type":"text","source_type":"VARCHAR"},{"name":"active","type":"boolean","source_type":"BOOLEAN"}],
  "backends":[{"backend":"duckdb","source":"fixture","reference":"project.dataset.rows"}]}'::jsonb);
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
DROP FUNCTION plugin_test.backend_ids(jsonb), plugin_test.backend_query(jsonb);
DELETE FROM backends.duckdb__sources WHERE name='fixture';
SELECT duckdb.raw_query('DROP MACRO proxy_fixture');
\o
SELECT 'pg_data_proxy backend composer passed';
