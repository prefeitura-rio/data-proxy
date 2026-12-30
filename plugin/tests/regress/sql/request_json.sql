\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages=warning;
SELECT duckdb.raw_query('LOAD ducklake; ATTACH ''ducklake:ducklake_catalog'' AS request_json_writer
(DATA_PATH ''s3://test-bucket/plugin/'',METADATA_SCHEMA ''default__plugin'');
CREATE TABLE request_json_writer.request_json_rows AS SELECT i::BIGINT id, ''row-'' || i::VARCHAR name FROM range(5) t(i)');
SELECT data_proxy.publish('default__plugin','request_json','{
 "source":"p.default__plugin.request_json_rows","scope":"default.plugin.rows","claim":"app.claim_sub",
 "settings":{"data_path":"s3://test-bucket/plugin/"},"rls":[],
 "columns":[{"name":"id","type":"bigint","source_type":"BIGINT"},{"name":"name","type":"text","source_type":"VARCHAR"}],
 "backends":[{"backend":"duckdb","source":"ducklake","coverage":"synced"}]}');
INSERT INTO data_proxy.state VALUES('p.default__plugin.request_json_rows','{"strategy":"full"}');
ALTER FOREIGN TABLE default__plugin.request_json OPTIONS(ADD unique_key 'id');
SELECT plugin_test.authenticate('all');
SET pg_data_proxy.explain_requests=on;
CREATE FUNCTION pg_temp.request_json(query text) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE plan jsonb; scan jsonb; BEGIN
 EXECUTE 'EXPLAIN (ANALYZE,FORMAT JSON,COSTS OFF) '||query INTO plan;
 scan:=jsonb_path_query_first(plan,'$.** ? (@."Node Type" == "Foreign Scan")');
 RETURN (scan->>'pg_data_proxy backend duckdb request')::jsonb;
END $$;
DO $$ DECLARE item record; actual jsonb; BEGIN
 FOR item IN SELECT * FROM (VALUES
  ('scalar predicate','SELECT id FROM default__plugin.request_json WHERE id=1',
   '{"predicates":{"exact":[{"column":"id","type":"bigint","op":"eq","value":"1"}]}}'::jsonb),
  ('nullable array','SELECT id FROM default__plugin.request_json WHERE id=ANY(ARRAY[1,NULL,3]::bigint[])',
   '{"predicates":{"exact":[{"column":"id","type":"bigint","op":"eq_any","value":["1",null,"3"]}]}}'),
  ('empty array','SELECT id FROM default__plugin.request_json WHERE id=ANY(ARRAY[]::bigint[])',
   '{"predicates":{"exact":[{"column":"id","type":"bigint","op":"eq_any","value":[]}]}}'),
  ('null test','SELECT id FROM default__plugin.request_json WHERE name IS NULL',
   '{"predicates":{"exact":[{"column":"name","type":"text","op":"is_null","value":null}]}}'),
  ('boolean tree','SELECT id FROM default__plugin.request_json WHERE id=1 OR id=3',
   '{"predicates":{"exact":[{"op":"or","args":[{"column":"id","type":"bigint","op":"eq","value":"1"},{"column":"id","type":"bigint","op":"eq","value":"3"}]}]}}'),
  ('order and limit','SELECT id FROM default__plugin.request_json ORDER BY id DESC NULLS LAST LIMIT 3',
   '{"order":[{"column":"id","type":"bigint","descending":true,"nulls_first":false}],"limit":"3"}'),
  ('unordered offset','SELECT id FROM default__plugin.request_json OFFSET 2 LIMIT 1','{"limit":"3"}'),
  ('aggregate','SELECT count(*) FROM default__plugin.request_json',
   '{"aggregate":{"group_by":[],"measures":[{"function":"count","column":"","output":"c0"}]}}')
 ) cases(name,query,expected) LOOP
  actual:=pg_temp.request_json(item.query)
   - ARRAY['version','request_id','table','sources','policy','options','operation','columns'];
  IF jsonb_send(actual) IS DISTINCT FROM jsonb_send(item.expected) THEN
   RAISE EXCEPTION 'request bytes differ for %: % / %',item.name,actual,item.expected;
  END IF;
 END LOOP;
 actual:=pg_temp.request_json(format('SELECT id FROM default__plugin.request_json WHERE name=%L',E'quote"\\snow雪'))
  - ARRAY['version','request_id','table','sources','policy','options','operation','columns'];
 IF jsonb_send(actual) IS DISTINCT FROM jsonb_send(jsonb_build_object('predicates',jsonb_build_object(
  'exact',jsonb_build_array(jsonb_build_object('column','name','type','text','op','eq','value',E'quote"\\snow雪'))))) THEN RAISE EXCEPTION 'escaped request bytes differ: %',actual; END IF;
 actual:=pg_temp.request_json('SELECT name,count(*) FROM default__plugin.request_json GROUP BY name');
 IF jsonb_send(actual->'columns') IS DISTINCT FROM
  jsonb_send('[{"name":"c0","type":"text"},{"name":"c1","type":"bigint"}]'::jsonb) OR
  jsonb_send(actual->'aggregate') IS DISTINCT FROM jsonb_send('{"group_by":[{"column":"name","output":"c0"}],
   "measures":[{"function":"count","column":"","output":"c1"}]}'::jsonb) THEN
  RAISE EXCEPTION 'aggregate request bytes differ: %',actual;
 END IF;
END $$;
DO $$ DECLARE actual jsonb; BEGIN
 actual:=pg_temp.request_json('SELECT name,api.approx_count_distinct(id,14) FROM default__plugin.request_json WHERE id=1 GROUP BY name');
 IF actual ?| ARRAY['version','request_id','operation','options'] OR actual->'predicates' ? 'hints' THEN
  RAISE EXCEPTION 'obsolete request fields remain: %',actual;
 END IF;
 IF actual->'aggregate' IS DISTINCT FROM '{"group_by":[{"column":"name","output":"c0"}],"measures":[
  {"function":"approx_count_distinct","column":"id","output":"c1","arguments":["14"]}]}'::jsonb THEN
  RAISE EXCEPTION 'custom aggregate request differs: %',actual;
 END IF;
END $$;
RESET pg_data_proxy.explain_requests;
DROP FOREIGN TABLE default__plugin.request_json;
DELETE FROM data_proxy.meta WHERE table_name='request_json';
DELETE FROM data_proxy.state WHERE table_name='p.default__plugin.request_json_rows';
SELECT duckdb.raw_query('DROP TABLE request_json_writer.request_json_rows');
\o
SELECT 'pg_data_proxy request JSON bytes passed';
