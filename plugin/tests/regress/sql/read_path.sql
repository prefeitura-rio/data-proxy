\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages = warning;

CREATE SERVER read_path_api FOREIGN DATA WRAPPER pg_data_proxy;
CREATE FOREIGN TABLE default__plugin.read_duckdb(id bigint OPTIONS (source_type 'BIGINT'), label text)
SERVER read_path_api OPTIONS (backends 'duckdb:ducklake');
GRANT SELECT ON default__plugin.read_duckdb TO "user";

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
  '[{"col":"id","attr":"id","ty":"BIGINT","grp":null}]'::jsonb,
  '[{"backend":"duckdb","source":"ducklake","coverage":"synced"}]'::jsonb
FROM unnest(ARRAY['read_duckdb']) name;
INSERT INTO data_proxy.state VALUES ('p.default__plugin.read_rows', '{"strategy":"full","signature":"read-path"}');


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
  '[{"col":"id","attr":"id","ty":"BIGINT","grp":null}]', '[{"backend":"duckdb","source":"ducklake","coverage":"synced"}]');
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
    FOREACH name IN ARRAY ARRAY['read_duckdb'] LOOP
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

ALTER FOREIGN TABLE default__plugin.read_duckdb OPTIONS (SET backends 'duckdb:ducklake,duckdb:ducklake,duckdb:ducklake');
UPDATE data_proxy.meta SET backends = '[
  {
    "backend": "duckdb",
    "source": "ducklake",
    "coverage": "synced"
  },
  {
    "backend": "duckdb",
    "source": "ducklake",
    "coverage": "synced"
  },
  {
    "backend": "duckdb",
    "source": "ducklake"
  }
]'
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
UPDATE data_proxy.backends SET enabled = false WHERE name = 'duckdb';
SET ROLE dp_api;
DO $$ BEGIN
  BEGIN
    PERFORM * FROM default__plugin.read_duckdb;
    RAISE EXCEPTION 'disabled backend returned a partial answer';
  EXCEPTION WHEN object_not_in_prerequisite_state THEN
    IF current_user <> 'dp_api' THEN RAISE EXCEPTION 'owner leaked after error'; END IF;
  END;
END $$;
RESET ROLE;
UPDATE data_proxy.backends SET enabled = true WHERE name = 'duckdb';
SET ROLE dp_api;
DO $$ BEGIN
  PERFORM set_config('rbac.schemas', '{}', true);
  BEGIN
    PERFORM * FROM default__plugin.read_duckdb;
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
  "version": 1,
  "policy": {
    "all": true
  },
  "table": {
    "schema": "default__plugin",
    "name": "read_duckdb"
  },
  "columns": [
    {
      "name": "id",
      "type": "BIGINT"
    },
    {
      "name": "label",
      "type": "VARCHAR"
    }
  ],
  "sources": [
    {
      "name": "ducklake",
      "reference": "read_rows",
      "include": [
        {
          "type": "all"
        }
      ],
      "exclude": []
    }
  ]
}'::jsonb
) t(id bigint,label text);
SELECT count(*) FROM plugin_test.request_scan('duckdb','{
  "version": 1,
  "policy": {
    "all": true
  },
  "table": {
    "schema": "default__plugin",
    "name": "read_duckdb",
    "settings": {
      "data_path": ""
    }
  },
  "columns": [
    {
      "name": "id",
      "type": "BIGINT"
    },
    {
      "name": "label",
      "type": "VARCHAR"
    }
  ],
  "sources": [
    {
      "name": "ducklake",
      "reference": "read_rows",
      "include": [
        {
          "type": "all"
        }
      ],
      "exclude": []
    }
  ]
}'::jsonb
) t(id bigint,label text);
\set ON_ERROR_STOP on
\set VERBOSITY default
\echo ok - a DuckLake request requires its published data path
CREATE TEMP TABLE request_boundary_meta AS SELECT * FROM data_proxy.meta WHERE table_name='read_duckdb';
DELETE FROM data_proxy.meta WHERE table_name='read_duckdb';
DO $$ DECLARE n bigint; BEGIN
  SELECT count(*) INTO n FROM plugin_test.request_scan('duckdb','{
  "version": 1,
  "policy": {
    "all": true
  },
  "table": {
    "schema": "default__plugin",
    "name": "read_duckdb",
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
      "name": "label",
      "type": "VARCHAR"
    }
  ],
  "sources": [
    {
      "name": "ducklake",
      "reference": "read_rows",
      "include": [
        {
          "type": "all"
        }
      ],
      "exclude": []
    }
  ]
}'::jsonb
  ) t(id bigint,label text);
  IF n=0 THEN RAISE EXCEPTION 'a self-contained request lost its rows'; END IF;
END $$;
INSERT INTO data_proxy.meta SELECT * FROM request_boundary_meta;
DROP TABLE request_boundary_meta;
DROP FUNCTION plugin_test.request_scan(text,jsonb);
\echo ok - a self-contained DuckLake request needs no core metadata row
DROP FOREIGN TABLE default__plugin.read_duckdb;
CREATE FOREIGN TABLE default__plugin.range_merge (
  id bigint, n numeric, day date, stamp timestamp, instant timestamptz, label text
) SERVER read_path_api OPTIONS (backends 'duckdb:ducklake');
SELECT duckdb.raw_query($q$CREATE TABLE writer_read_path.range_rows AS
  SELECT i AS id, i::DECIMAL(10,2) AS n, DATE '2026-01-01' + i::INTEGER AS day,
    TIMESTAMP '2026-01-01' + i * INTERVAL '1 day' AS stamp,
    TIMESTAMPTZ '2026-01-01 00:00:00+00' + i * INTERVAL '1 day' AS instant,
    lpad(i::VARCHAR, 4, '0') AS label FROM range(370) t(i)$q$);
INSERT INTO data_proxy.meta
(schema_name, table_name, source_table, scope_path, claim_setting, settings, column_names, rls_mappings, backends)
VALUES ('default__plugin', 'range_merge', 'p.default__plugin.range_rows', 'default.plugin.rows', 'app.claim_sub',
  '{"data_path":"s3://test-bucket/plugin/"}', ARRAY['id','n','day','stamp','instant','label'], '[]',
  '[{"backend":"duckdb","source":"ducklake","coverage":"synced"}]');
INSERT INTO data_proxy.state VALUES ('p.default__plugin.range_rows', '{"strategy":"full"}');
CREATE FUNCTION plugin_test.range_query(jsonb) RETURNS text
AS '$libdir/pg_data_proxy_duckdb', 'pg_data_proxy_compose_backend_query' LANGUAGE C STABLE STRICT;
SET timezone = 'America/Sao_Paulo';
SELECT duckdb.raw_query('SET TimeZone=''Asia/Tokyo''');
SELECT plugin_test.authenticate('all');
DO $$
DECLARE item record; selections jsonb; merged jsonb; raw_request jsonb; query text; actual text; expected text;
BEGIN
  FOR item IN SELECT * FROM (VALUES
    ('adjacent', 'id', '1', '2', '2', '3', 1),
    ('overlapping', 'id', '1', '3', '2', '4', 1),
    ('gap', 'id', '1', '2', '3', '4', 2),
    ('unsorted', 'id', '2', '3', '1', '2', 1),
    ('empty', 'id', '1', '1', '2', '3', 1),
    ('date', 'day', '2026-01-02', '2026-01-03', '2026-01-03', '2026-01-04', 1),
    ('timestamp', 'stamp', '2026-01-02 00:00:00', '2026-01-03 00:00:00', '2026-01-03 00:00:00', '2026-01-04 00:00:00', 1),
    ('timestamptz', 'instant', '2026-01-02 00:00:00+00', '2026-01-03 00:00:00+00', '2026-01-03 03:00:00+03', '2026-01-04 00:00:00+00', 1),
    ('numeric', 'n', '1.25', '1.75', '1.75', '2.25', 1),
    ('text stays unmerged', 'label', '0001', '0002', '0002', '0003', 2),
    ('mixed columns', 'id', '1', '2', '2', '3', 2),
    ('remainder stays unchanged', 'id', '1', '2', '2', '3', 2)
  ) cases(label, column_name, lo1, hi1, lo2, hi2, expected_ranges) LOOP
    selections := jsonb_build_array(
      jsonb_build_object('type','range','column',item.column_name,'lower',item.lo1,'upper',item.hi1),
      jsonb_build_object('type','range','column',item.column_name,'lower',item.lo2,'upper',item.hi2));
    IF item.label = 'mixed columns' THEN
      selections := selections || '[{"type":"range","column":"day","lower":"2026-01-04","upper":"2026-01-05"}]';
    ELSIF item.label = 'remainder stays unchanged' THEN
      selections := selections || '[{"type":"remainder","column":"id","start":"1","end":"369"}]';
    END IF;
    UPDATE data_proxy.state SET state = jsonb_build_object('partitions',
      (SELECT jsonb_object_agg(i::text,jsonb_build_object('selection',s)) FROM jsonb_array_elements(selections) WITH ORDINALITY t(s,i)))
      WHERE table_name='p.default__plugin.range_rows';
    SELECT a.include INTO STRICT merged FROM data_proxy.access('default__plugin.range_merge') a;
    IF jsonb_array_length(merged) <> item.expected_ranges THEN
      RAISE EXCEPTION '%: expected % selections, got %', item.label, item.expected_ranges, merged;
    END IF;
    IF item.label = 'remainder stays unchanged'
      AND NOT merged @> '[{"type":"remainder","column":"id","start":"1","end":"369"}]' THEN
      RAISE EXCEPTION 'range normalization changed the remainder';
    END IF;
    SELECT string_agg(id::text, ',' ORDER BY id) INTO actual FROM default__plugin.range_merge;
    raw_request := jsonb_build_object('version',1,'operation','scan',
      'table','{"schema":"default__plugin","name":"range_merge","settings":{"data_path":"s3://test-bucket/plugin/"}}'::jsonb,
      'policy','{"all":true}'::jsonb,'columns','[{"name":"id","type":"BIGINT"}]'::jsonb,
      'sources',jsonb_build_array(jsonb_build_object('name','ducklake','reference','range_rows','include',selections,'exclude','[]'::jsonb)));
    query := plugin_test.range_query(raw_request);
    EXECUTE format($q$SELECT string_agg(r['id']::text,',' ORDER BY r['id']::bigint) FROM duckdb.query(%L) r$q$, query) INTO expected;
    IF actual IS DISTINCT FROM expected THEN
      RAISE EXCEPTION '%: merged rows % differ from unmerged rows %', item.label, actual, expected;
    END IF;
  END LOOP;
END $$;
UPDATE data_proxy.state SET state = '{"partitions":{"bad":{"selection":{"type":"range","column":"id","lower":"3","upper":"1"}}}}'
WHERE table_name='p.default__plugin.range_rows';
DO $$ BEGIN
  BEGIN
    PERFORM * FROM data_proxy.access('default__plugin.range_merge');
    RAISE EXCEPTION 'reversed synced range succeeded';
  EXCEPTION WHEN data_exception THEN NULL;
  END;
END $$;
UPDATE data_proxy.state SET state = '{"partitions":{}}'
WHERE table_name='p.default__plugin.range_rows';
DO $$ BEGIN
  IF EXISTS (SELECT FROM data_proxy.access('default__plugin.range_merge'))
    OR (SELECT count(*) FROM default__plugin.range_merge) <> 0 THEN
    RAISE EXCEPTION 'empty published partitions returned rows';
  END IF;
END $$;
UPDATE data_proxy.state SET state = '{"partitions":{"bad":{"selection":{"type":"unknown"}}}}'
WHERE table_name='p.default__plugin.range_rows';
DO $$ BEGIN
  BEGIN
    PERFORM * FROM data_proxy.access('default__plugin.range_merge');
    RAISE EXCEPTION 'unknown partition selection succeeded';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;
END $$;
UPDATE data_proxy.state SET state = jsonb_build_object('partitions',
  (SELECT jsonb_object_agg(i::text,jsonb_build_object('selection',jsonb_build_object('type','time_range','column','day',
    'lower',(DATE '2026-01-01'+i)::text,'upper',(DATE '2026-01-02'+i)::text))) FROM generate_series(0,364) i))
WHERE table_name='p.default__plugin.range_rows';
DO $$ DECLARE selections jsonb; query text; BEGIN
  SELECT a.include INTO STRICT selections FROM data_proxy.access('default__plugin.range_merge') a;
  IF jsonb_array_length(selections) <> 1 OR selections->0->>'lower' <> '2026-01-01' OR selections->0->>'upper' <> '2027-01-01' THEN
    RAISE EXCEPTION '365 daily partitions did not merge: %', selections;
  END IF;
  query := plugin_test.range_query(jsonb_build_object('version',1,'operation','scan',
    'table','{"schema":"default__plugin","name":"range_merge","settings":{"data_path":"s3://test-bucket/plugin/"}}'::jsonb,
    'policy','{"all":true}'::jsonb,'columns','[{"name":"id","type":"BIGINT"}]'::jsonb,
    'sources',jsonb_build_array(jsonb_build_object('name','ducklake','reference','range_rows','include',selections,'exclude','[]'::jsonb))));
  IF regexp_count(query, '"day" >=') <> 1 OR regexp_count(query, '"day" <') <> 1 THEN
    RAISE EXCEPTION '365 daily partitions produced multiple composed ranges: %', query;
  END IF;
  IF (SELECT count(*) FROM default__plugin.range_merge) <> 365 THEN
    RAISE EXCEPTION 'daily range normalization lost rows';
  END IF;
END $$;
RESET timezone;
SELECT duckdb.raw_query('SET TimeZone=''UTC''');
DROP FUNCTION plugin_test.range_query(jsonb);
DROP FOREIGN TABLE default__plugin.range_merge;
DELETE FROM data_proxy.meta WHERE table_name='range_merge';
DELETE FROM data_proxy.state WHERE table_name='p.default__plugin.range_rows';
SELECT duckdb.raw_query('DROP TABLE writer_read_path.range_rows');

DROP SERVER read_path_api;
DELETE FROM data_proxy.meta WHERE table_name IN ('read_duckdb');
DELETE FROM data_proxy.state WHERE table_name = 'p.default__plugin.read_rows';
DROP TABLE plugin_test.read_reference, plugin_test.read_snapshot;
\o
SELECT 'pg_data_proxy backend read path passed';
