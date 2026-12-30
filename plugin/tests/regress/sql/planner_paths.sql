\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages=warning;
SELECT duckdb.raw_query('LOAD ducklake; ATTACH ''ducklake:ducklake_catalog'' AS planner_writer (DATA_PATH ''s3://test-bucket/plugin/'',METADATA_SCHEMA ''default__plugin''); CREATE TABLE
  planner_writer.planner_rows AS SELECT i::BIGINT id,''row-'' || i::VARCHAR name FROM range(5000) t(i)');
SELECT data_proxy.publish('default__plugin','planner_paths','{
  "source": "p.default__plugin.planner_rows",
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
      "name": "name",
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
INSERT INTO data_proxy.state VALUES('p.default__plugin.planner_rows','{"strategy":"full","signature":"planner"}');
SELECT plugin_test.authenticate('all');
CREATE FUNCTION pg_temp.foreign_plan(query text, executed boolean DEFAULT false) RETURNS jsonb LANGUAGE plpgsql AS $$
DECLARE plan jsonb; BEGIN
 EXECUTE 'EXPLAIN (' || CASE WHEN executed THEN 'ANALYZE, ' ELSE '' END || 'FORMAT JSON, COSTS OFF) ' || query INTO plan;
 RETURN jsonb_path_query_first(plan,'$.** ? (@."Node Type" == "Foreign Scan")');
END$$;
DO $$ DECLARE plan jsonb; n bigint; BEGIN
 plan := pg_temp.foreign_plan('SELECT * FROM default__plugin.planner_paths LIMIT 10',true);
 n := (plan->>'pg_data_proxy backend duckdb rows')::bigint;
 IF n<>10 THEN RAISE EXCEPTION 'unordered LIMIT fetched %, expected 10',n; END IF;
 plan := pg_temp.foreign_plan('SELECT * FROM default__plugin.planner_paths OFFSET 2 LIMIT 10',true);
 n := (plan->>'pg_data_proxy backend duckdb rows')::bigint;
 IF n<>12 THEN RAISE EXCEPTION 'unordered OFFSET fetched %, expected 12',n; END IF;
 plan := pg_temp.foreign_plan('SELECT * FROM default__plugin.planner_paths WHERE length(name)>0 LIMIT 10',true);
 IF (plan->>'pg_data_proxy backend duckdb rows')::bigint<=10 THEN RAISE EXCEPTION 'local qualification permitted a cut'; END IF;
 plan := pg_temp.foreign_plan('SELECT DISTINCT name FROM default__plugin.planner_paths LIMIT 10',true);
 IF (plan->>'pg_data_proxy backend duckdb rows')::bigint<=10 THEN RAISE EXCEPTION 'DISTINCT permitted a cut'; END IF;
END$$;
CREATE COLLATION plugin_test.en_us (provider=libc,locale='en_US.UTF-8');
ALTER FOREIGN TABLE default__plugin.planner_paths ALTER COLUMN name TYPE text COLLATE "C";
DO $$ DECLARE plan jsonb; BEGIN
 plan:=pg_temp.foreign_plan('SELECT * FROM default__plugin.planner_paths WHERE name > ''b'' COLLATE plugin_test.en_us');
 IF (plan->>'pg_data_proxy predicate candidates')::int<>0 THEN RAISE EXCEPTION 'operator collation override pushed incorrectly'; END IF;
END$$;
ALTER FOREIGN TABLE default__plugin.planner_paths ALTER COLUMN name TYPE text COLLATE plugin_test.en_us;
DO $$ DECLARE plan jsonb; BEGIN
 plan:=pg_temp.foreign_plan('SELECT * FROM default__plugin.planner_paths WHERE name = ''row-1''');
 IF (plan->>'pg_data_proxy predicate candidates')::int<>0 THEN RAISE EXCEPTION 'non-C column pushed incorrectly'; END IF;
END$$;
CREATE TEMP TABLE planner_parents(id bigint);
INSERT INTO planner_parents VALUES (1),(2);
ANALYZE planner_parents;
ALTER FOREIGN TABLE default__plugin.planner_paths OPTIONS (ADD startup_cost '0');
SET enable_hashjoin=off;
SET enable_mergejoin=off;
SET enable_material=off;
DO $$ DECLARE plan jsonb; actual bigint[]; BEGIN
 plan:=pg_temp.foreign_plan('SELECT f.id FROM planner_parents p JOIN default__plugin.planner_paths f ON f.id=p.id');
 IF (plan->>'pg_data_proxy predicate candidates')::int<>1 THEN RAISE EXCEPTION 'join has no exact parameterized scan: %',plan; END IF;
 SELECT array_agg(f.id ORDER BY f.id) INTO actual FROM planner_parents p JOIN default__plugin.planner_paths f ON f.id=p.id;
 IF actual IS DISTINCT FROM ARRAY[1,2]::bigint[] THEN RAISE EXCEPTION 'parameterized join differs'; END IF;
END$$;
INSERT INTO planner_parents VALUES(NULL),(6000);
DO $$ DECLARE total bigint; matched bigint; BEGIN
 SELECT count(*),count(f.id) INTO total,matched FROM planner_parents p LEFT JOIN default__plugin.planner_paths f ON p.id=f.id;
 IF total<>4 OR matched<>2 THEN RAISE EXCEPTION 'parameterized outer join lost NULL semantics: %/%',total,matched; END IF;
END$$;
RESET enable_hashjoin;
RESET enable_mergejoin;
RESET enable_material;
TRUNCATE planner_parents;
INSERT INTO planner_parents SELECT generate_series(0,999);
ANALYZE planner_parents;
ALTER FOREIGN TABLE default__plugin.planner_paths OPTIONS (DROP startup_cost);
DO $$ DECLARE plan jsonb; total bigint; BEGIN
 plan:=pg_temp.foreign_plan('SELECT f.id FROM planner_parents p JOIN default__plugin.planner_paths f USING(id)');
 IF (plan->>'pg_data_proxy predicate candidates')::int<>0 THEN
  RAISE EXCEPTION 'default startup cost encouraged repeated foreign scans: %',plan;
 END IF;
 SELECT count(*) INTO total FROM planner_parents p JOIN default__plugin.planner_paths f USING(id);
 IF total<>1000 THEN RAISE EXCEPTION 'costed join lost rows: %',total; END IF;
END $$;
DROP FOREIGN TABLE default__plugin.planner_paths;
DROP COLLATION plugin_test.en_us;
DELETE FROM data_proxy.meta WHERE table_name='planner_paths';
DELETE FROM data_proxy.state WHERE table_name='p.default__plugin.planner_rows';
SELECT duckdb.raw_query('DROP TABLE planner_writer.planner_rows');
\o
SELECT 'pg_data_proxy planner paths passed';
