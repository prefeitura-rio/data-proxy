\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages = warning;
CREATE SCHEMA attacker AUTHORIZATION "user";
CREATE FUNCTION attacker.jsonb_build_object(text, jsonb) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
BEGIN RAISE EXCEPTION 'attacker function executed as %', current_user; END $$;
ALTER FUNCTION attacker.jsonb_build_object(text, jsonb) OWNER TO "user";
CREATE FUNCTION attacker.jsonb_build_object(text, text, text, text, text, text[]) RETURNS jsonb LANGUAGE plpgsql STABLE AS $$
BEGIN RAISE EXCEPTION 'attacker composer function executed as %', current_user; END $$;
ALTER FUNCTION attacker.jsonb_build_object(text, text, text, text, text, text[]) OWNER TO "user";
SELECT data_proxy.publish('default__plugin', 'owner_composed', '{
  "source": "p.default__plugin.rows",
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
RESET ROLE;
UPDATE data_proxy.backends SET enabled=false WHERE name='duckdb';
SET ROLE dp_api;
DO $$ DECLARE original text:=current_setting('search_path'); BEGIN
 BEGIN
  PERFORM * FROM default__plugin.owner_composed;
  RAISE EXCEPTION 'disabled backend succeeded';
 EXCEPTION WHEN object_not_in_prerequisite_state THEN
  IF current_user<>'dp_api' OR current_setting('search_path')<>original THEN
   RAISE EXCEPTION 'error retained the owner execution context';
  END IF;
 END;
END $$;
RESET ROLE;
RESET search_path;
DROP FUNCTION attacker.jsonb_build_object(text, jsonb), attacker.jsonb_build_object(text, text, text, text, text, text[]);
DROP SCHEMA attacker;
UPDATE data_proxy.backends SET enabled=true WHERE name='duckdb';
ALTER FOREIGN TABLE default__plugin.owner_composed OPTIONS(ADD unique_key 'id');
CREATE TEMP TABLE owner_capabilities AS SELECT capabilities FROM data_proxy.backends WHERE name='duckdb';
CREATE TEMP TABLE owner_expected AS SELECT count(*) AS n FROM default__plugin.owner_composed;
PREPARE owner_cached_count AS SELECT count(*) FROM default__plugin.owner_composed;
UPDATE data_proxy.backends SET capabilities='{}' WHERE name='duckdb';
DO $$ DECLARE item record; plan jsonb; n bigint; BEGIN
 FOR item IN SELECT * FROM (VALUES
  ('predicate','SELECT id FROM default__plugin.owner_composed WHERE id=1'),
  ('nested predicate','SELECT id FROM default__plugin.owner_composed WHERE id=1 OR id=2'),
  ('ordering','SELECT id FROM default__plugin.owner_composed ORDER BY id LIMIT 1'),
  ('aggregate','EXECUTE owner_cached_count'),
  ('limit','SELECT id FROM default__plugin.owner_composed LIMIT 1')
 ) cases(label,query) LOOP
  EXECUTE 'EXPLAIN (FORMAT JSON) '||item.query INTO plan;
  IF plan::text LIKE '%backend exact%' OR plan::text ~ 'pg_data_proxy (ordering keys|predicate candidates)": [1-9]' THEN
   RAISE EXCEPTION 'registry update retained undeclared %: %',item.label,plan;
  END IF;
 END LOOP;
 EXECUTE 'EXECUTE owner_cached_count' INTO n;
 IF n IS DISTINCT FROM (SELECT owner_expected.n FROM owner_expected) THEN
  RAISE EXCEPTION 'local aggregate after registry update lost rows';
 END IF;
END $$;
UPDATE data_proxy.backends SET capabilities=(SELECT capabilities FROM owner_capabilities) WHERE name='duckdb';
DEALLOCATE owner_cached_count;
DROP TABLE owner_capabilities,owner_expected;
DROP FOREIGN TABLE default__plugin.owner_composed;
DELETE FROM data_proxy.meta WHERE table_name='owner_composed';
\o
SELECT 'pg_data_proxy owner context passed';
