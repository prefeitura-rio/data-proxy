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
DO $$
DECLARE saved_capabilities jsonb; item record; packet jsonb; count_ bigint;
  base jsonb := '{
  "version": 1,
  "policy": {
    "all": true
  },
  "table": {
    "schema": "default__plugin",
    "name": "rows",
    "settings": {
      "data_path": "s3://test-bucket/plugin/"
    }
  },
  "columns": [
    {
      "name": "id",
      "type": "BIGINT"
    },
    {
      "name": "name",
      "type": "VARCHAR"
    }
  ],
  "sources": [
    {
      "name": "ducklake",
      "reference": "rows",
      "include": [
        {
          "type": "all"
        }
      ],
      "exclude": []
    }
  ]
}';
BEGIN
  SELECT b.capabilities INTO saved_capabilities FROM data_proxy.backends b WHERE name='duckdb';
  FOR item IN SELECT * FROM (VALUES
    ('predicate','predicates','{"predicates":{"exact":[{"column":"id","type":"bigint","op":"eq","value":"1"}]}}'::jsonb),
    ('nested predicate','predicates','{"predicates":{"exact":[{"op":"not","args":[{"op":"or","args":[{"column":"id","type":"bigint","op":"eq","value":"2"}]}]}]}}'::jsonb),
    ('ordering','order','{"order":[{"column":"id","type":"bigint","descending":false,"nulls_first":false}]}'::jsonb),
    ('aggregate','aggregates','{"columns":[{"name":"n","type":"BIGINT"}],"aggregate":{"group_by":[],"measures":[{"function":"count","column":"","output":"n"}]}}'::jsonb),
    ('limit','limit','{"limit":"1"}'::jsonb)
  ) cases(label,category,work) LOOP
    UPDATE data_proxy.backends SET capabilities=CASE item.category
      WHEN 'predicates' THEN jsonb_set(saved_capabilities,'{predicates,bigint}','["neq"]')
      WHEN 'order' THEN jsonb_set(saved_capabilities,'{order,bigint}','[]')
      WHEN 'aggregates' THEN jsonb_set(saved_capabilities,'{aggregates}','["sum"]')
      ELSE saved_capabilities - item.category END WHERE name='duckdb';
    packet := base || item.work;
    BEGIN
      IF item.category='aggregates' THEN
        PERFORM * FROM plugin_test.owner_scan('duckdb',packet) t(n bigint);
      ELSE
        PERFORM * FROM plugin_test.owner_scan('duckdb',packet) t(id bigint,name text);
      END IF;
      RAISE EXCEPTION 'undeclared % succeeded',item.label;
    EXCEPTION WHEN feature_not_supported THEN NULL;
    END;
  END LOOP;
  UPDATE data_proxy.backends SET capabilities=saved_capabilities WHERE name='duckdb';
  SELECT count(*) INTO count_ FROM plugin_test.owner_scan('duckdb',base ||
    '{"predicates":{"exact":[{"column":"id","type":"bigint","op":"eq","value":"1"}]}}'::jsonb) t(id bigint,name text);
  IF count_ <> 1 THEN RAISE EXCEPTION 'declared predicate returned % rows',count_; END IF;
END $$;

DROP FUNCTION plugin_test.owner_scan(text, jsonb);
\o
SELECT 'pg_data_proxy owner context passed';
