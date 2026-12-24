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
CREATE SCHEMA attacker AUTHORIZATION "user";
CREATE FUNCTION attacker.jsonb_build_object(text, jsonb) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
BEGIN RAISE EXCEPTION 'attacker function executed as %', current_user; END $$;
ALTER FUNCTION attacker.jsonb_build_object(text, jsonb) OWNER TO "user";
CREATE FUNCTION attacker.jsonb_build_object(text, text, text, text, text, text[]) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
BEGIN RAISE EXCEPTION 'attacker composer function executed as %', current_user; END $$;
ALTER FUNCTION attacker.jsonb_build_object(text, text, text, text, text, text[]) OWNER TO "user";
SELECT data_proxy.publish('default__plugin', 'owner_composed', '{
  "source":"p.default__plugin.rows", "scope":"default.plugin.rows", "claim":"app.claim_sub",
  "settings":{"data_path":"s3://test-bucket/plugin/"}, "rls":[],
  "columns":[{"name":"id","type":"bigint","source_type":"BIGINT"}],
  "backends":[{"backend":"duckdb","source":"ducklake","coverage":"synced"}]
}');
SELECT plugin_test.authenticate('all');
SET ROLE dp_api;
SET search_path = attacker, pg_catalog;
DO $$
DECLARE original text := current_setting('search_path');
BEGIN
  IF (SELECT count(*) FROM default__plugin.owner_composed) = 0 THEN
    RAISE EXCEPTION 'DuckDB scan produced no authorized rows';
  END IF;
  IF current_user <> 'dp_api' OR current_setting('search_path') <> original THEN
    RAISE EXCEPTION 'backend retained the owner execution context';
  END IF;
END $$;
-- A separate statement keeps the expected-error subtransaction outside the DuckDB read.
DO $$ DECLARE original text:=current_setting('search_path'); BEGIN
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
DROP FOREIGN TABLE default__plugin.owner_composed;
DELETE FROM data_proxy.meta WHERE table_name = 'owner_composed';
DROP FUNCTION plugin_test.owner_scan(text, jsonb);
\o
SELECT 'pg_data_proxy owner context passed';
