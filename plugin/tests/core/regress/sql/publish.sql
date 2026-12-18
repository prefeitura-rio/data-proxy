\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages = warning;

CREATE FUNCTION backends.publish_test(request jsonb) RETURNS SETOF record LANGUAGE sql STABLE AS $$
  SELECT 7::bigint, 'value'::text
  WHERE request -> 'policy' = '{"all":true}'::jsonb
    AND request -> 'sources' -> 0 ->> 'reference' = 'orders''; SELECT 1'
    AND request -> 'columns' -> 1 ->> 'type' = 'VARCHAR'
$$;
SELECT backends.register('publishtest', 'backends.publish_test(jsonb)', 1, '{}', '{}');
CREATE TABLE plugin_test.publication(definition jsonb);
INSERT INTO plugin_test.publication VALUES ('{
  "source":"p.default__plugin.rows", "scope":"default.plugin.rows", "claim":"app.claim_sub",
  "settings":{"data_path":"s3://test-bucket/plugin/"}, "rls":[],
  "columns":[{"name":"id","type":"bigint","source_type":"BIGINT"},{"name":"label","type":"text","source_type":"VARCHAR"}],
  "backends":[{"backend":"publishtest","reference":"orders''; SELECT 1"}]
}');
SELECT data_proxy.publish('default__plugin', 'published', definition) FROM plugin_test.publication;
SELECT plugin_test.authenticate('all');
SET ROLE dp_api;
DO $$ BEGIN
  IF (SELECT string_agg(id::text || ':' || label, ',') FROM default__plugin.published) IS DISTINCT FROM '7:value' THEN
    RAISE EXCEPTION 'published backend table returned incorrect rows';
  END IF;
  BEGIN
    PERFORM data_proxy.publish('default__plugin', 'forbidden', '{}');
    RAISE EXCEPTION 'request role published a table';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
END $$;
RESET ROLE;
SELECT data_proxy.publish('default__plugin', 'published', definition) FROM plugin_test.publication;
DO $$ BEGIN
  IF (SELECT count(*) FROM default__plugin.published) <> 1 THEN RAISE EXCEPTION 'republish lost rows'; END IF;
  BEGIN
    PERFORM data_proxy.publish('default__plugin', 'published',
      jsonb_set((SELECT definition FROM plugin_test.publication), '{columns,0,type}', '"integer); SELECT 1"'));
    RAISE EXCEPTION 'publisher accepted an invalid type';
  EXCEPTION WHEN syntax_error OR undefined_object OR invalid_parameter_value THEN NULL;
  END;
  IF (SELECT count(*) FROM default__plugin.published) <> 1 THEN RAISE EXCEPTION 'invalid publish damaged the table'; END IF;
END $$;
CREATE TABLE default__plugin.publish_native(id bigint);
INSERT INTO default__plugin.publish_native VALUES (42);
DO $$ BEGIN
  BEGIN
    PERFORM data_proxy.publish('default__plugin', 'publish_native', (SELECT definition FROM plugin_test.publication));
    RAISE EXCEPTION 'publisher replaced a native table';
  EXCEPTION WHEN wrong_object_type THEN NULL;
  END;
  IF (SELECT id FROM default__plugin.publish_native) <> 42 THEN RAISE EXCEPTION 'publisher lost native data'; END IF;
END $$;
DROP TABLE default__plugin.publish_native;
CREATE FOREIGN DATA WRAPPER publish_other;
CREATE SERVER publish_other FOREIGN DATA WRAPPER publish_other;
CREATE FOREIGN TABLE default__plugin.publish_external(id bigint) SERVER publish_other;
DO $$ BEGIN
  BEGIN
    PERFORM data_proxy.publish('default__plugin', 'publish_external', (SELECT definition FROM plugin_test.publication));
    RAISE EXCEPTION 'publisher replaced a table of another FDW';
  EXCEPTION WHEN wrong_object_type THEN NULL;
  END;
END $$;
DROP FOREIGN TABLE default__plugin.publish_external;
DROP SERVER publish_other;
DROP FOREIGN DATA WRAPPER publish_other;
DROP FOREIGN TABLE default__plugin.published;
DELETE FROM data_proxy.meta WHERE table_name = 'published';
DROP TABLE plugin_test.publication;
SELECT backends.unregister('publishtest');
DROP FUNCTION backends.publish_test(jsonb);
\o
SELECT 'pg_data_proxy publication passed';
