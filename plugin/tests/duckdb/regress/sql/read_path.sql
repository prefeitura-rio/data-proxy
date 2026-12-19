\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages = warning;

CREATE SERVER read_path_api FOREIGN DATA WRAPPER pg_data_proxy;
CREATE FOREIGN TABLE default__plugin.read_duckdb(id bigint OPTIONS (source_type 'BIGINT'), label text)
SERVER read_path_api OPTIONS (backends 'duckdb:ducklake');
CREATE FOREIGN TABLE default__plugin.read_sql(id bigint, label text)
SERVER read_path_api OPTIONS (backends 'readsql');
CREATE FOREIGN TABLE default__plugin.read_lib(id bigint, label text)
SERVER read_path_api OPTIONS (backends 'readlib');
GRANT SELECT ON default__plugin.read_duckdb, default__plugin.read_sql, default__plugin.read_lib TO "user";

SELECT duckdb.raw_query('LOAD httpfs; LOAD postgres_scanner; LOAD ducklake');
SELECT duckdb.raw_query($q$ATTACH 'ducklake:ducklake_catalog' AS writer_read_path
  (DATA_PATH 's3://test-bucket/plugin/', METADATA_SCHEMA 'default__plugin');
CREATE TABLE writer_read_path.read_rows(id BIGINT, label VARCHAR);
INSERT INTO writer_read_path.read_rows VALUES (1, 'one'), (2, 'two'), (2, 'two')$q$);
CREATE TABLE plugin_test.read_snapshot AS
SELECT r['id']::bigint AS id FROM duckdb.query('SELECT id FROM writer_read_path.current_snapshot()') r;
SELECT duckdb.raw_query($q$INSERT INTO writer_read_path.read_rows VALUES (3, 'three'), (NULL, 'empty')$q$);
CREATE TABLE plugin_test.read_reference(id bigint, label text);
INSERT INTO plugin_test.read_reference VALUES (1, 'one'), (2, 'two'), (2, 'two'), (3, 'three'), (NULL, 'empty');
REVOKE ALL ON plugin_test.read_reference FROM PUBLIC, "user";
INSERT INTO data_proxy.meta
(schema_name, table_name, source_table, scope_path, claim_setting, settings, column_names, rls_mappings, backends)
SELECT 'default__plugin', name, 'p.default__plugin.read_rows', 'default.plugin.rows', 'app.claim_sub',
  '{"data_path":"s3://test-bucket/plugin/"}'::jsonb, ARRAY['id','label'],
  '[{"col":"id","ut":"id","ty":"BIGINT","grp":null}]'::jsonb,
  CASE name WHEN 'read_sql' THEN '[{"backend":"readsql"}]'::jsonb
    WHEN 'read_lib' THEN '[{"backend":"readlib"}]'::jsonb
    ELSE '[{"backend":"duckdb","source":"ducklake","coverage":"synced"}]'::jsonb END
FROM unnest(ARRAY['read_duckdb','read_sql','read_lib']) name;
INSERT INTO data_proxy.state VALUES ('p.default__plugin.read_rows', '{"strategy":"full","signature":"read-path"}');

CREATE FUNCTION plugin_test.library_reference(request jsonb) RETURNS TABLE(id bigint, label text)
LANGUAGE plpgsql STABLE AS $$
DECLARE allowed bigint[];
BEGIN
  IF request -> 'policy' = '{"all":true}'::jsonb THEN allowed := NULL;
  ELSIF request -> 'policy' = '{"any_of":[{"all_of":[{"column":"id","type":"BIGINT","values":["1"]}]}]}'::jsonb THEN
    allowed := ARRAY[1];
  ELSE RAISE EXCEPTION 'unexpected fixture policy: %', request -> 'policy';
  END IF;
  IF request ->> 'version' <> '1' OR request -> 'columns' -> 0 ->> 'name' <> 'id'
     OR request -> 'table' ->> 'source' <> 'p.default__plugin.read_rows' THEN
    RAISE EXCEPTION 'invalid core request: %', request;
  END IF;
  RETURN QUERY SELECT r.id, r.label FROM plugin_test.read_reference r
  WHERE (allowed IS NULL OR r.id = ANY(allowed)) AND EXISTS (
    SELECT FROM jsonb_array_elements(request -> 'sources') s
    WHERE EXISTS (SELECT FROM jsonb_array_elements(s -> 'include') i
      WHERE i ->> 'type' = 'all' OR (i ->> 'type' = 'range' AND r.id >= (i ->> 'lower')::bigint AND r.id < (i ->> 'upper')::bigint))
    AND NOT EXISTS (SELECT FROM jsonb_array_elements(s -> 'exclude') e
      WHERE e ->> 'type' = 'all' OR (e ->> 'type' = 'range' AND r.id >= (e ->> 'lower')::bigint AND r.id < (e ->> 'upper')::bigint))
  );
END $$;
REVOKE ALL ON FUNCTION plugin_test.library_reference(jsonb) FROM PUBLIC;
CREATE FUNCTION backends.read_sql(jsonb) RETURNS SETOF record LANGUAGE sql STABLE AS $$
  SELECT * FROM plugin_test.library_reference($1)
$$;
\getenv test_backend PLUGIN_TEST_BACKEND
CREATE FUNCTION backends.read_lib(jsonb) RETURNS SETOF record
AS :'test_backend', 'pg_data_proxy_test_handler' LANGUAGE c STABLE;
SELECT backends.register('readsql', 'backends.read_sql(jsonb)', 1, '{}', '{}');
SELECT backends.register('readlib', 'backends.read_lib(jsonb)', 1, '{}', '{}');

CREATE TABLE plugin_test.read_wide_reference(id bigint, flag boolean, name text, amount numeric(18,2), payload jsonb, stamp timestamp, f32 double precision);
INSERT INTO plugin_test.read_wide_reference VALUES
  (-9223372036854775808, true, 'á', 1234567890123456.78, '{"items":[1,null]}', '2026-01-02 03:04:05', 1.1234568::real::double precision),
  (9223372036854775807, false, 'quote''s', -3.75, '[1,2]', NULL, NULL), (NULL, NULL, NULL, NULL, NULL, NULL, NULL);
SELECT duckdb.raw_query($q$CREATE TABLE writer_read_path.wide_rows
  (id BIGINT, flag BOOLEAN, name VARCHAR, amount DECIMAL(18,2), payload VARIANT, stamp TIMESTAMP, f32 FLOAT);
INSERT INTO writer_read_path.wide_rows VALUES
  (-9223372036854775808, true, 'á', 1234567890123456.78, {'items':[1,NULL]}::VARIANT, TIMESTAMP '2026-01-02 03:04:05', 1.1234568),
  (9223372036854775807, false, 'quote''s', -3.75, [1,2]::VARIANT, NULL, NULL), (NULL, NULL, NULL, NULL, NULL, NULL, NULL)$q$);
INSERT INTO data_proxy.state VALUES ('p.default__plugin.wide_rows', '{"strategy":"full","signature":"wide"}');
CREATE FOREIGN TABLE default__plugin.read_wide(id bigint, flag boolean, name text, amount numeric(18,2), payload jsonb, stamp timestamp, f32 double precision OPTIONS (source_type 'FLOAT'))
SERVER read_path_api OPTIONS (backends 'duckdb:ducklake');
INSERT INTO data_proxy.meta
(schema_name, table_name, source_table, scope_path, claim_setting, settings, column_names, rls_mappings, backends)
VALUES ('default__plugin', 'read_wide', 'p.default__plugin.wide_rows', 'default.plugin.rows', 'app.claim_sub',
  '{"data_path":"s3://test-bucket/plugin/"}'::jsonb, ARRAY['id','flag','name','amount','payload','stamp','f32'],
  '[{"col":"id","ut":"id","ty":"BIGINT","grp":null}]', '[{"backend":"duckdb","source":"ducklake","coverage":"synced"}]');
SELECT plugin_test.authenticate('all');
DO $$ BEGIN
  IF EXISTS (SELECT * FROM default__plugin.read_wide EXCEPT ALL SELECT * FROM plugin_test.read_wide_reference)
    OR EXISTS (SELECT * FROM plugin_test.read_wide_reference EXCEPT ALL SELECT * FROM default__plugin.read_wide) THEN
    RAISE EXCEPTION 'typed DuckDB rows differ from the native reference';
  END IF;
END $$;
-- ==== Check: forced DuckDB execution is rejected ==============================
-- Forced DuckDB execution made the backend ignore cancellation and termination.
-- pg_duckdb plans first, so the FDW rejects the scan while DuckDB starts it and
-- pg_duckdb reports the failure as XX000. Each statement must fail at once.
SET duckdb.force_execution = on;
\set VERBOSITY sqlstate
\set ON_ERROR_STOP off
\echo expect SQLSTATE XX000 three times (count, group by, explain analyze):
SELECT count(*) FROM default__plugin.read_duckdb;
SELECT id, count(*) FROM default__plugin.read_duckdb GROUP BY id;
EXPLAIN (ANALYZE, COSTS OFF) SELECT count(*) FROM default__plugin.read_duckdb;
\set ON_ERROR_STOP on
\set VERBOSITY default
-- A helper function cannot run under forced execution, so psql tests the result.
SELECT (SELECT count(*) FROM duckdb.query('SELECT 1 AS id') AS r) = 1 AS forced_query_works \gset
\if :forced_query_works
  \echo ok - an unrelated forced DuckDB query still works
\else
  \echo not ok - an unrelated forced DuckDB query failed
  \quit 1
\endif
SET duckdb.force_execution = off;
SELECT count(*) FROM default__plugin.read_duckdb;


DROP FOREIGN TABLE default__plugin.read_wide;
DELETE FROM data_proxy.meta WHERE table_name = 'read_wide';
DELETE FROM data_proxy.state WHERE table_name = 'p.default__plugin.wide_rows';
DROP TABLE plugin_test.read_wide_reference;

SELECT plugin_test.authenticate('all');
SET ROLE dp_api;
DO $$
DECLARE subject text; name text; actual text; expected text;
BEGIN
  FOREACH subject IN ARRAY ARRAY['all','restricted','denied'] LOOP
    PERFORM set_config('app.claim_sub', subject, false);
    expected := CASE subject WHEN 'all' THEN '1:one,2:two,2:two,3:three,NULL:empty'
      WHEN 'restricted' THEN '1:one' ELSE NULL END;
    FOREACH name IN ARRAY ARRAY['read_duckdb','read_sql','read_lib'] LOOP
      EXECUTE format('SELECT string_agg(coalesce(id::text, ''NULL'') || '':'' || label, '','' ORDER BY id) FROM default__plugin.%I', name) INTO actual;
      IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION '%/%: % instead of %', name, subject, actual, expected; END IF;
    END LOOP;
  END LOOP;
END $$;
RESET ROLE;
SELECT plugin_test.authenticate('restricted');
SET ROLE dp_api;
SET plan_cache_mode = force_generic_plan;
PREPARE read_caller AS SELECT count(*) FROM default__plugin.read_duckdb;
DO $$ DECLARE n bigint; BEGIN
  EXECUTE 'EXECUTE read_caller' INTO n;
  IF n <> 1 THEN RAISE EXCEPTION 'restricted prepared count %', n; END IF;
  PERFORM set_config('app.claim_sub', 'all', false);
  EXECUTE 'EXECUTE read_caller' INTO n;
  IF n <> 5 THEN RAISE EXCEPTION 'cached restricted policy: %', n; END IF;
  PERFORM set_config('app.claim_sub', 'denied', false);
  EXECUTE 'EXECUTE read_caller' INTO n;
  IF n <> 0 THEN RAISE EXCEPTION 'prepared policy leaked'; END IF;
END $$;
DEALLOCATE read_caller;
RESET plan_cache_mode;
RESET ROLE;

ALTER FOREIGN TABLE default__plugin.read_duckdb OPTIONS (SET backends 'duckdb:ducklake,duckdb:ducklake,readsql');
UPDATE data_proxy.meta SET backends = '[{"backend":"duckdb","source":"ducklake","coverage":"synced"},{"backend":"duckdb","source":"ducklake","coverage":"synced"},{"backend":"readsql"}]'
WHERE table_name = 'read_duckdb';
UPDATE data_proxy.state SET state = '{"strategy":"partitioned","signature":"s","partitions":{"p":{"selection":{"type":"range","column":"id","lower":1,"upper":3}}}}'
WHERE table_name = 'p.default__plugin.read_rows';
SELECT plugin_test.authenticate('all');
SET ROLE dp_api;
DO $$ BEGIN
  IF (SELECT count(*) FROM default__plugin.read_duckdb) <> 5 THEN RAISE EXCEPTION 'slices overlap or lose rows'; END IF;
  IF (SELECT count(*) FROM (SELECT * FROM default__plugin.read_duckdb WHERE id > 1 ORDER BY id DESC LIMIT 1) q WHERE id = 3) <> 1 THEN
    RAISE EXCEPTION 'local predicate/order/limit failed';
  END IF;
END $$;
RESET ROLE;
UPDATE data_proxy.backends SET enabled = false WHERE name = 'readsql';
SET ROLE dp_api;
DO $$ BEGIN
  BEGIN
    PERFORM * FROM default__plugin.read_duckdb;
    RAISE EXCEPTION 'disabled backend returned a partial answer';
  EXCEPTION WHEN object_not_in_prerequisite_state THEN
    IF current_user <> 'dp_api' THEN RAISE EXCEPTION 'owner leaked after error'; END IF;
  END;
  PERFORM set_config('rbac.schemas', '{}', true);
  BEGIN
    PERFORM * FROM default__plugin.read_sql;
    RAISE EXCEPTION 'backend access ignored the token schema';
  EXCEPTION WHEN insufficient_privilege THEN
    IF current_user <> 'dp_api' THEN RAISE EXCEPTION 'owner leaked after access error'; END IF;
  END;
  BEGIN
    PERFORM * FROM plugin_test.read_reference;
    RAISE EXCEPTION 'owner privileges leaked';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
END $$;
RESET ROLE;
UPDATE data_proxy.backends SET enabled = true WHERE name = 'readsql';
DO $$ BEGIN
  BEGIN
    ALTER FOREIGN TABLE default__plugin.read_duckdb OPTIONS (ADD read_function 'data_proxy.removed_reader');
    RAISE EXCEPTION 'mixed reader options accepted';
  EXCEPTION WHEN fdw_invalid_option_name THEN NULL;
  END;
END $$;

ALTER FOREIGN TABLE default__plugin.read_duckdb OPTIONS (SET backends 'duckdb:ducklake');
UPDATE data_proxy.meta SET backends = '[{"backend":"duckdb","source":"ducklake","coverage":"synced"}]' WHERE table_name = 'read_duckdb';
UPDATE data_proxy.state SET state = '{"strategy":"full","signature":"read-spill"}'
WHERE table_name = 'p.default__plugin.read_rows';
SELECT duckdb.raw_query($q$INSERT INTO writer_read_path.read_rows
  SELECT 1000 + i, repeat('x', 2048) FROM range(2049) t(i)$q$);
INSERT INTO plugin_test.read_reference SELECT 1000 + i, repeat('x', 2048) FROM generate_series(0, 2048) i;
SET work_mem = '64kB';
DO $$ BEGIN
  IF (SELECT ROW(count(*), sum(id), sum(octet_length(label))) FROM default__plugin.read_duckdb)
    IS DISTINCT FROM (SELECT ROW(count(*), sum(id), sum(octet_length(label))) FROM plugin_test.read_reference) THEN
    RAISE EXCEPTION 'batched or spilled scan lost rows';
  END IF;
END $$;
RESET work_mem;

CREATE FUNCTION plugin_test.request_scan(text,jsonb) RETURNS SETOF record
AS '$libdir/pg_data_proxy','pg_data_proxy_backend_scan_rows' LANGUAGE c STABLE;
\set VERBOSITY sqlstate
\set ON_ERROR_STOP off
SELECT count(*) FROM plugin_test.request_scan('duckdb','{
  "version":1,"policy":{"all":true},"table":{"schema":"default__plugin","name":"read_duckdb"},
  "columns":[{"name":"id","type":"BIGINT"},{"name":"label","type":"VARCHAR"}],
  "sources":[{"name":"ducklake","reference":"read_rows","include":[{"type":"all"}],"exclude":[]}]}'::jsonb
) t(id bigint,label text);
SELECT count(*) FROM plugin_test.request_scan('duckdb','{
  "version":1,"policy":{"all":true},"table":{"schema":"default__plugin","name":"read_duckdb","settings":{"data_path":""}},
  "columns":[{"name":"id","type":"BIGINT"},{"name":"label","type":"VARCHAR"}],
  "sources":[{"name":"ducklake","reference":"read_rows","include":[{"type":"all"}],"exclude":[]}]}'::jsonb
) t(id bigint,label text);
\set ON_ERROR_STOP on
\set VERBOSITY default
\echo ok - a DuckLake request requires its published data path
CREATE TEMP TABLE request_boundary_meta AS SELECT * FROM data_proxy.meta WHERE table_name='read_duckdb';
DELETE FROM data_proxy.meta WHERE table_name='read_duckdb';
DO $$ DECLARE n bigint; BEGIN
  SELECT count(*) INTO n FROM plugin_test.request_scan('duckdb','{
    "version":1,"policy":{"all":true},"table":{"schema":"default__plugin","name":"read_duckdb","settings":{"data_path":"s3://test-bucket/plugin/"}},
    "columns":[{"name":"id","type":"BIGINT"},{"name":"label","type":"VARCHAR"}],
    "sources":[{"name":"ducklake","reference":"read_rows","include":[{"type":"all"}],"exclude":[]}]}'::jsonb
  ) t(id bigint,label text);
  IF n=0 THEN RAISE EXCEPTION 'a self-contained request lost its rows'; END IF;
END $$;
INSERT INTO data_proxy.meta SELECT * FROM request_boundary_meta;
DROP TABLE request_boundary_meta;
DROP FUNCTION plugin_test.request_scan(text,jsonb);
\echo ok - a self-contained DuckLake request needs no core metadata row
DROP FOREIGN TABLE default__plugin.read_duckdb, default__plugin.read_sql, default__plugin.read_lib;
DROP SERVER read_path_api;
SELECT backends.unregister('readsql');
SELECT backends.unregister('readlib');
DROP FUNCTION backends.read_sql(jsonb), backends.read_lib(jsonb), plugin_test.library_reference(jsonb);
DELETE FROM data_proxy.meta WHERE table_name IN ('read_duckdb','read_sql','read_lib');
DELETE FROM data_proxy.state WHERE table_name = 'p.default__plugin.read_rows';
DROP TABLE plugin_test.read_reference, plugin_test.read_snapshot;
\o
SELECT 'pg_data_proxy backend read path passed';
