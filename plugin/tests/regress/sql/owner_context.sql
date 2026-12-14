\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages = warning;
CREATE FUNCTION plugin_test.owner_scan(text, jsonb) RETURNS SETOF record
AS '$libdir/pg_data_proxy', 'pg_data_proxy_backend_scan_rows' LANGUAGE c STABLE;
REVOKE ALL ON FUNCTION plugin_test.owner_scan(text, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION plugin_test.owner_scan(text, jsonb) TO "user";
CREATE FUNCTION backends.owner_probe(jsonb) RETURNS SETOF record LANGUAGE sql STABLE AS $$
  SELECT 7::bigint, current_user::text
$$;
SELECT backends.register('ownerprobe', 'backends.owner_probe(jsonb)', 1, '{}', '{}');
CREATE SCHEMA attacker AUTHORIZATION "user";
CREATE FUNCTION attacker.jsonb_build_object(text, jsonb) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
BEGIN RAISE EXCEPTION 'attacker function executed as %', current_user; END $$;
ALTER FUNCTION attacker.jsonb_build_object(text, jsonb) OWNER TO "user";
CREATE FUNCTION attacker.jsonb_build_object(text, text, text, text, text, text[]) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
BEGIN RAISE EXCEPTION 'attacker composer function executed as %', current_user; END $$;
ALTER FUNCTION attacker.jsonb_build_object(text, text, text, text, text, text[]) OWNER TO "user";
CREATE FUNCTION plugin_test.owner_compose(regclass) RETURNS text
AS '$libdir/pg_data_proxy', 'pg_data_proxy_compose_query' LANGUAGE c STABLE STRICT;
REVOKE ALL ON FUNCTION plugin_test.owner_compose(regclass) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION plugin_test.owner_compose(regclass) TO "user";
SELECT data_proxy.publish('default__plugin', 'owner_table', '{
  "source":"p.default__plugin.rows", "scope":"default.plugin.rows", "claim":"app.claim_sub",
  "data_path":"s3://test-bucket/plugin/", "rls":[],
  "columns":[{"name":"id","type":"bigint","source_type":"BIGINT"},{"name":"label","type":"text","source_type":"VARCHAR"}],
  "backends":[{"backend":"ownerprobe"}]
}');
SELECT data_proxy.publish('default__plugin', 'owner_composed', '{
  "source":"p.default__plugin.rows", "scope":"default.plugin.rows", "claim":"app.claim_sub",
  "data_path":"s3://test-bucket/plugin/", "rls":[],
  "columns":[{"name":"id","type":"bigint","source_type":"BIGINT"}],
  "backends":[{"backend":"duckdb","source":"ducklake"}]
}');
SELECT plugin_test.authenticate('all');
SET ROLE dp_api;
SET search_path = attacker, pg_catalog;
DO $$
DECLARE actual text; original text := current_setting('search_path'); expected text;
BEGIN
  SELECT pg_get_userbyid(extowner) INTO expected FROM pg_extension WHERE extname = 'pg_data_proxy';
  SELECT label INTO actual FROM plugin_test.owner_scan('ownerprobe', '{"version":1,"policy":{"all":true}}') t(id bigint, label text);
  IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION 'backend did not execute as owner'; END IF;
  SELECT label INTO actual FROM default__plugin.owner_table;
  IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION 'table scan did not execute as owner'; END IF;
  IF plugin_test.owner_compose('default__plugin.owner_composed') IS NULL THEN
    RAISE EXCEPTION 'composer produced no authorized query';
  END IF;
  IF current_user <> 'dp_api' OR current_setting('search_path') <> original THEN
    RAISE EXCEPTION 'backend retained the owner execution context';
  END IF;
  BEGIN
    PERFORM * FROM plugin_test.owner_scan('missing_owner_probe', '{"version":1,"policy":{"all":true}}') t(id bigint, label text);
    RAISE EXCEPTION 'missing backend succeeded';
  EXCEPTION WHEN object_not_in_prerequisite_state THEN
    IF current_user <> 'dp_api' OR current_setting('search_path') <> original THEN
      RAISE EXCEPTION 'error retained the owner execution context';
    END IF;
  END;
END $$;
RESET ROLE;
RESET search_path;
DROP FUNCTION attacker.jsonb_build_object(text, jsonb), attacker.jsonb_build_object(text, text, text, text, text, text[]);
DROP SCHEMA attacker;
DROP FOREIGN TABLE default__plugin.owner_table, default__plugin.owner_composed;
DELETE FROM data_proxy.meta WHERE table_name IN ('owner_table','owner_composed');
SELECT backends.unregister('ownerprobe');
DROP FUNCTION backends.owner_probe(jsonb), plugin_test.owner_scan(text, jsonb), plugin_test.owner_compose(regclass);
\o
SELECT 'pg_data_proxy owner context passed';
