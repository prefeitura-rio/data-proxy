\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on

-- =============================================================================
-- application: the foreign tables of the application API, over real DuckLake data.
--
-- Proves, for the foreign table default__plugin.rows and its variants:
--   * Scan, aggregate, filter and order results equal the native table plugin_test.reference.
--   * The exposed types are bigint, boolean, numeric, jsonb and timestamp.
--   * Every supported scalar and array predicate form gives the three-valued result of
--     PostgreSQL. Ordering keeps NULL placement and sends no local Sort when the reader
--     can sort. A collated, cast, mixed or unordered table keeps a local Sort.
--   * EXPLAIN ANALYZE filters in DuckLake. A generic plan rebinds each parameter and the
--     subject on every execution.
--   * Role permission, project and schema scope, snapshot headers and forged filter headers
--     are checked before any source read. Packets cannot inject SQL.
--   * A merged source with fallback keeps a local sort and each row once.
--   * A transaction keeps its snapshot across a publication.
--
-- Needs:  the application fixture (setup.sql, context.sql). Subjects: all, restricted, denied.
-- Output: each `ok - ...` line in expected/application.out is one passed group of checks.
--         `expect SQLSTATE PT404` marks the error that the test provokes on purpose.
-- =============================================================================

-- Silence query output. \echo labels still print, because \echo ignores \o.
\o /dev/null
SET client_min_messages = warning;

-- ==== Fixture =================================================================
\getenv fixtures PLUGIN_FIXTURES
\ir :fixtures/context.sql
SET standard_conforming_strings = on;
DO $$ BEGIN IF plugin_test.literal_probe() IS DISTINCT FROM 'a'||chr(39)||'b'||chr(92)||'c' THEN RAISE EXCEPTION 'query literal changed'; END IF; END $$;
DISCARD PLANS;
SET standard_conforming_strings = off;
DO $$ BEGIN IF plugin_test.literal_probe() IS DISTINCT FROM 'a'||chr(39)||'b'||chr(92)||'c' THEN RAISE EXCEPTION 'query literal depends on string settings'; END IF; END $$;
\echo ok - a rendered literal is the same under standard_conforming_strings on and off
SET standard_conforming_strings = on;

-- The foreign tables under test, all on the same reader data_proxy.read_plugin:
--   rows       ordered (reader can sort)
--   unordered  no ordering option, so PostgreSQL sorts
--   merged     reads read_plugin_merged (a fallback source)
CREATE EXTENSION dblink;
CREATE SERVER plugin_api FOREIGN DATA WRAPPER pg_data_proxy;
CREATE FOREIGN TABLE default__plugin.rows(id bigint, flag boolean, name text, amount numeric, payload jsonb, stamp timestamp)
SERVER plugin_api OPTIONS (read_function 'data_proxy.read_plugin', ordering 'true');
CREATE FOREIGN TABLE default__plugin.unordered(id bigint, flag boolean, name text, amount numeric, payload jsonb, stamp timestamp)
SERVER plugin_api OPTIONS (read_function 'data_proxy.read_plugin');
CREATE FOREIGN TABLE default__plugin.merged(id bigint, flag boolean, name text, amount numeric, payload jsonb, stamp timestamp)
SERVER plugin_api OPTIONS (read_function 'data_proxy.read_plugin_merged');
GRANT SELECT ON default__plugin.rows, default__plugin.unordered, default__plugin.merged TO "user";


-- ==== Helpers ================================================================

-- Compare exposed foreign-table results with a native PostgreSQL relation.
CREATE FUNCTION plugin_test.equal_rows(projection text, suffix text DEFAULT '') RETURNS void
LANGUAGE plpgsql AS $$
DECLARE actual jsonb; expected jsonb;
BEGIN
  EXECUTE format('SELECT jsonb_agg(to_jsonb(r)) FROM (SELECT %s FROM default__plugin.rows %s) r', projection, suffix) INTO actual;
  EXECUTE format('SELECT jsonb_agg(to_jsonb(r)) FROM (SELECT %s FROM plugin_test.reference %s) r', projection, suffix) INTO expected;
  IF actual IS DISTINCT FROM expected THEN
    RAISE EXCEPTION 'foreign rows differ for % %: % versus %', projection, suffix, actual, expected;
  END IF;
END
$$;

-- Require exact SQLSTATEs and leave the same backend usable after each error.
CREATE FUNCTION plugin_test.error(command text, expected text, message text DEFAULT NULL) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  BEGIN
    EXECUTE command;
  EXCEPTION WHEN OTHERS THEN
    IF SQLSTATE = expected AND (message IS NULL OR position(message IN SQLERRM) > 0) THEN RETURN; END IF;
    RAISE;
  END;
  RAISE EXCEPTION 'expected % from %', expected, command;
END
$$;

-- Verify the complete ordered result of a prepared statement without subtransactions.
CREATE FUNCTION plugin_test.ordered_ids(command text, expected bigint[]) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE actual bigint[] := ARRAY[]::bigint[]; item record;
BEGIN
  FOR item IN EXECUTE command LOOP actual := array_append(actual,item.id); END LOOP;
  IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION 'prepared order changed: % versus %',actual,expected; END IF;
END
$$;

-- Check sort placement and public estimates without executing an ordinary plan.
CREATE FUNCTION plugin_test.plan(query text, sorted boolean, candidates int DEFAULT -1) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE plan jsonb; scan jsonb;
BEGIN
  EXECUTE 'EXPLAIN (FORMAT JSON) ' || query INTO plan;
  IF jsonb_path_exists(plan, '$.** ? (@."Node Type" == "Sort")') = sorted THEN
    RAISE EXCEPTION 'wrong sort placement: %', plan;
  END IF;
  scan := jsonb_path_query_first(plan, '$.** ? (@."Node Type" == "Foreign Scan")');
  IF scan IS NULL OR (scan ->> 'Plan Rows')::int <> 1000 THEN
    RAISE EXCEPTION 'missing scan or private estimate: %', plan;
  END IF;
  IF candidates >= 0 AND (scan ->> 'pg_data_proxy predicate candidates')::int <> candidates THEN
    RAISE EXCEPTION 'unexpected candidate classification: %', scan;
  END IF;
END
$$;

-- ==== Check: results equal the native table ===================================
SELECT plugin_test.authenticate('all');
SET ROLE dp_api;
SELECT plugin_test.equal_rows('*', 'ORDER BY id NULLS LAST');
SELECT plugin_test.equal_rows('count(*),count(name),sum(amount),avg(amount),min(id),max(id)');
DO $$ BEGIN IF coalesce(nullif(current_setting('response.headers',true),''),'[]')::jsonb NOT IN ('[]'::jsonb,'{}'::jsonb) THEN RAISE EXCEPTION 'private scan set HTTP response headers'; END IF; END $$;
\echo ok - a full scan and the basic aggregates equal the native table, and a scan sets no HTTP response header

-- Return types and the JSON/VARIANT boundary belong to the exposed SQL API.
DO $$
DECLARE types text[];
BEGIN
  SELECT ARRAY[pg_typeof(id)::text,pg_typeof(flag)::text,pg_typeof(amount)::text,pg_typeof(payload)::text,pg_typeof(stamp)::text]
  INTO types FROM default__plugin.rows WHERE id=1;
  IF types IS DISTINCT FROM ARRAY['bigint','boolean','numeric','jsonb','timestamp without time zone'] THEN
    RAISE EXCEPTION 'wrong exposed types: %', types;
  END IF;
  IF NOT (SELECT payload -> 'items' -> 1 = 'null'::jsonb FROM default__plugin.rows WHERE id=1) THEN
    RAISE EXCEPTION 'VARIANT NULL or JSON projection changed';
  END IF;
END
$$;
\echo ok - the exposed types are bigint, boolean, numeric, jsonb and timestamp, and a JSON null inside VARIANT stays


-- ==== Check: predicates =======================================================
-- Every supported scalar and array form must match native three-valued filtering.
DO $$
DECLARE condition text;
BEGIN
  FOREACH condition IN ARRAY ARRAY[
    'id=1','id<>2','id<2::smallint','id<=2::integer','id>1','id>=3','id IS NULL','flag IS NOT NULL',
    'flag=true','flag=false','flag IS NULL','id>1 AND length(name)>0','name COLLATE "C">''beta''',
    'id=1 OR flag IS NULL','id::numeric>2','payload ->> ''text''=''á''',
    'id=ANY(ARRAY[1,3]::bigint[])','id=ANY(ARRAY[1,2]::smallint[])','id=ANY(ARRAY[1,2]::integer[])',
    'id=ANY(ARRAY[1,NULL,3,1]::bigint[])','id<>ALL(ARRAY[2,NULL]::bigint[])',
    'id=ANY(ARRAY[]::bigint[])','id<>ALL(ARRAY[]::bigint[])',
    'id=ANY(NULL::bigint[])','id<>ALL(NULL::bigint[])','id=ANY(ARRAY[NULL]::bigint[])',
    'id=ANY(ARRAY[[1,2],[3,NULL]]::bigint[])','id=ANY(''[-2:-1]={1,2}''::bigint[])',
    'id=ANY(ARRAY[''-9223372036854775808''::bigint,''9223372036854775807''::bigint])',
    'flag=ANY(ARRAY[false,NULL])','flag<>ALL(ARRAY[true,NULL])','flag<>ALL(ARRAY[]::boolean[])',
    'id>ANY(ARRAY[1,2])','name=ANY(ARRAY[''alpha'',''delta''])'
  ] LOOP
    PERFORM plugin_test.equal_rows('*', 'WHERE ' || condition || ' ORDER BY id NULLS LAST');
  END LOOP;
END
$$;
\echo ok - every supported scalar and array predicate form returns the native three-valued result


-- ==== Check: ordering and local sorts =========================================
-- Explicit NULL placement and multiple keys must agree with PostgreSQL ordering.
DO $$
DECLARE column_name text; direction text; placement text;
BEGIN
  FOREACH column_name IN ARRAY ARRAY['id','flag'] LOOP
    FOREACH direction IN ARRAY ARRAY['ASC','DESC'] LOOP
      FOREACH placement IN ARRAY ARRAY['FIRST','LAST'] LOOP
        PERFORM plugin_test.equal_rows(column_name, format('ORDER BY %I %s NULLS %s',column_name,direction,placement));
        PERFORM plugin_test.plan(format('SELECT %I FROM default__plugin.rows ORDER BY %I %s NULLS %s',column_name,column_name,direction,placement),true);
      END LOOP;
    END LOOP;
  END LOOP;
  PERFORM plugin_test.equal_rows('*','ORDER BY flag DESC NULLS FIRST,id ASC NULLS LAST');
END
$$;
\echo ok - id and flag, both directions and both NULL placements, equal the native order and send no local Sort
SELECT plugin_test.plan('SELECT id FROM default__plugin.rows WHERE id>1 AND length(name)>0 ORDER BY id',true,1);
SELECT plugin_test.plan('SELECT id FROM default__plugin.rows ORDER BY name COLLATE "C"',false);
SELECT plugin_test.plan('SELECT id FROM default__plugin.rows ORDER BY id::numeric',false);
SELECT plugin_test.plan('SELECT id FROM default__plugin.rows ORDER BY id,name COLLATE "C"',false);
SELECT plugin_test.plan('SELECT id FROM default__plugin.unordered ORDER BY id',false);
SELECT plugin_test.equal_rows('*','WHERE name LIKE ''%a%'' ORDER BY id DESC NULLS LAST LIMIT 2 OFFSET 1');
\echo ok - a filtered ordered scan has no local Sort. A collated, cast, mixed or unordered key keeps one


-- ==== Check: EXPLAIN ANALYZE ==================================================
-- EXPLAIN ANALYZE must execute real DuckLake filtering without a local Sort.
DO $$
DECLARE plan jsonb;
BEGIN
  EXECUTE 'EXPLAIN (ANALYZE,FORMAT JSON) SELECT id FROM default__plugin.rows WHERE id>1 AND length(name)>0 ORDER BY id' INTO plan;
  IF plan -> 0 -> 'Plan' ->> 'Node Type' <> 'Foreign Scan'
    OR (plan -> 0 -> 'Plan' ->> 'Rows Removed by Filter')::numeric <> 0
    OR (plan -> 0 -> 'Plan' ->> 'Actual Rows')::numeric <> 4 THEN
    RAISE EXCEPTION 'filter did not execute in DuckLake: %',plan;
  END IF;
END
$$;
\echo ok - EXPLAIN ANALYZE filters in DuckLake: 4 rows, nothing removed locally, no Sort


-- ==== Check: generic plans rebind parameters and subject ======================
-- Generic parameters and row policies must rebind on every execution.
SET plan_cache_mode = force_generic_plan;
PREPARE plugin_array(bigint[]) AS SELECT count(*) FROM default__plugin.rows WHERE id=ANY($1);
PREPARE plugin_order(bigint) AS SELECT id FROM default__plugin.rows WHERE id>$1 ORDER BY id DESC LIMIT 2 OFFSET 1;
DO $$
DECLARE n bigint;
BEGIN
  EXECUTE 'EXECUTE plugin_array(ARRAY[1,2,3])' INTO n;
  IF n <> 3 THEN RAISE EXCEPTION 'generic array lost members'; END IF;
  EXECUTE 'EXECUTE plugin_array(ARRAY[]::bigint[])' INTO n;
  IF n <> 0 THEN RAISE EXCEPTION 'empty generic array reused values'; END IF;
  EXECUTE 'EXECUTE plugin_array(NULL)' INTO n;
  IF n <> 0 THEN RAISE EXCEPTION 'NULL generic array reused values'; END IF;
END
$$;
SELECT plugin_test.ordered_ids($q$EXECUTE plugin_order('-9223372036854775808')$q$,ARRAY[4,3]::bigint[]);
SELECT plugin_test.ordered_ids($q$EXECUTE plugin_order('9223372036854775807')$q$,ARRAY[]::bigint[]);
\echo ok - a generic array rebinds members, empty and NULL, and an ordered page keeps its order at the int64 limits
RESET ROLE;
SELECT plugin_test.authenticate('restricted');
SET ROLE dp_api;
DO $$
DECLARE ids bigint[];
BEGIN
  SELECT array_agg(id) INTO ids FROM default__plugin.rows ORDER BY 1;
  IF ids IS DISTINCT FROM ARRAY[1::bigint] THEN RAISE EXCEPTION 'unit policy escaped: %',ids; END IF;
END
$$;
SELECT plugin_test.ordered_ids($q$EXECUTE plugin_order('-9223372036854775808')$q$,ARRAY[]::bigint[]);
\echo ok - subject restricted sees only row 1, also through a prepared ordered page
RESET ROLE;
SELECT plugin_test.authenticate('denied');
SET ROLE dp_api;
DO $$
DECLARE n bigint;
BEGIN
  EXECUTE 'EXECUTE plugin_array(ARRAY[1,2,3])' INTO n;
  IF n <> 0 THEN RAISE EXCEPTION 'generic array retained another subject'; END IF;
END
$$;
SELECT plugin_test.plan('SELECT id FROM default__plugin.rows ORDER BY id',true);
\echo ok - subject denied finds 0 rows through the prepared array
RESET ROLE;
SELECT plugin_test.authenticate('all');
SET ROLE dp_api;
SELECT plugin_test.ordered_ids($q$EXECUTE plugin_order('-9223372036854775808')$q$,ARRAY[4,3]::bigint[]);
\echo ok - subject all gets its rows back through the same prepared statements
RESET ROLE;
DEALLOCATE plugin_array;
DEALLOCATE plugin_order;
RESET plan_cache_mode;


-- ==== Check: permission and scope =============================================
-- Read permission and project/schema scope remain authoritative before source reads.
SELECT plugin_test.authenticate('all','dp_policy');
SET ROLE dp_policy;
SELECT plugin_test.error('SELECT count(*) FROM default__plugin.rows','42501');
RESET ROLE;
SELECT plugin_test.authenticate('all','dp_api','other',',other__plugin,');
SET ROLE dp_api;
DO $$ BEGIN IF (SELECT count(*) FROM default__plugin.rows) <> 0 THEN RAISE EXCEPTION 'scope escaped'; END IF; END $$;
RESET ROLE;
SELECT plugin_test.authenticate('all','dp_api','other',',*,');
SET ROLE dp_api;
DO $$ BEGIN IF (SELECT count(*) FROM default__plugin.rows) <> 0 THEN RAISE EXCEPTION 'project wildcard escaped'; END IF; END $$;
RESET ROLE;
SELECT plugin_test.authenticate('all');
SET ROLE dp_api;
SELECT plugin_test.error('SELECT duckdb.raw_query(''SELECT 1'')','XX000','not been granted the duckdb.postgres_role');
RESET ROLE;
\echo ok - dp_policy has no read permission (42501), another project, a project wildcard and another schema scope see 0 rows
\echo ok - a request role cannot call duckdb.raw_query


-- ==== Check: snapshot and filter headers ======================================
-- Snapshot headers are validated only after authorization, and filter headers are ignored.
SELECT set_config('request.headers',jsonb_build_object('x-ducklake-snapshot',(SELECT id::text FROM plugin_test.snapshots WHERE name='first'),'x-ducklake-filter','{"where":"FALSE","limit":1}')::text,false);
SET ROLE dp_api;
DO $$ BEGIN IF (SELECT count(*) FROM default__plugin.rows) <> 3 THEN RAISE EXCEPTION 'snapshot or forged header changed the rowset'; END IF; END $$;
RESET ROLE;
\echo ok - a pinned snapshot returns its 3 rows, and a forged filter header changes nothing
SET request.headers = '{"x-ducklake-snapshot":"not-a-number"}';
SET ROLE dp_api;
SELECT plugin_test.error('SELECT count(*) FROM default__plugin.rows','PT400');
RESET ROLE;
\echo ok - a non-numeric snapshot header raises PT400
SET request.headers = '{"x-ducklake-snapshot":"999999"}';
SET ROLE dp_api;
\set VERBOSITY sqlstate
\set ON_ERROR_STOP off
\echo expect SQLSTATE PT404 (unknown snapshot) for an authorized subject:
SELECT count(*) FROM default__plugin.rows;
\set ON_ERROR_STOP on
\set VERBOSITY default
RESET ROLE;
SELECT plugin_test.authenticate('denied');
SET ROLE dp_api;
DO $$ BEGIN IF (SELECT count(*) FROM default__plugin.rows) <> 0 THEN RAISE EXCEPTION 'denied snapshot request returned rows'; END IF; END $$;
RESET ROLE;
\echo ok - a denied subject gets 0 rows and no error for an unknown snapshot, because authorization comes first
SET request.headers = '{}';
SELECT plugin_test.authenticate('all');


-- ==== Check: untrusted packets ================================================
-- Untrusted packets cannot inject SQL, override policy or advertise partial ordering.
SELECT plugin_test.error($q$SELECT * FROM data_proxy.read_plugin('{"operation":"scan","version":1,"sql":"SELECT 1"}')$q$,'22023');
SELECT plugin_test.error($q$SELECT * FROM data_proxy.read_plugin('{"operation":"scan","version":1,"limit":1}')$q$,'22023');
SELECT plugin_test.error($q$SELECT * FROM data_proxy.read_plugin('{"operation":"scan","version":1,"order_by":[{"column":"name","type":"bigint","direction":"asc","nulls":"last"}]}')$q$,'22023');
SELECT plugin_test.error($q$SELECT * FROM data_proxy.read_plugin('{"operation":"scan","version":1,"order_by":[{"column":"id","type":"bigint","direction":"asc;SELECT 1","nulls":"last"}]}')$q$,'22023');
SELECT plugin_test.error($q$SELECT * FROM data_proxy.read_plugin_merged('{"operation":"scan","version":1,"order_by":[{"column":"id","type":"bigint","direction":"asc","nulls":"last"}]}')$q$,'22023');
\echo ok - SQL, a limit, a wrong ordering column, an injected direction and ordering on a merged source raise 22023


-- ==== Check: merged sources ===================================================
-- Merged sources retain a local global sort and never lose either coverage segment.
UPDATE data_proxy.state SET state='{"partitions":{"remainder":{"selection":{"type":"remainder","column":"id","start":1,"end":4}}}}' WHERE table_name='p.default__plugin.rows';
SET ROLE dp_api;
SELECT plugin_test.plan('SELECT id FROM default__plugin.merged ORDER BY id',false);
DO $$
DECLARE actual bigint[]; expected bigint[];
BEGIN
  SELECT array_agg(id ORDER BY id NULLS LAST) INTO actual FROM default__plugin.merged;
  SELECT array_agg(id ORDER BY id NULLS LAST) INTO expected FROM plugin_test.reference;
  IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION 'merged source lost or duplicated rows: % versus %',actual,expected; END IF;
END
$$;
\echo ok - a merged source keeps a local Sort and returns every row once
RESET ROLE;
UPDATE data_proxy.state SET state='{"strategy":"full","signature":"plugin-fixture"}' WHERE table_name='p.default__plugin.rows';


-- ==== Check: a transaction keeps its snapshot =================================
-- Count and page scans retain the transaction snapshot across concurrent publication.
SELECT dblink_connect('publisher', 'dbname=pg_data_proxy_regress host=127.0.0.1 port=' || current_setting('port') || ' user=test password=test');
BEGIN;
DO $$ BEGIN IF (SELECT count(*) FROM default__plugin.rows) <> 7 THEN RAISE EXCEPTION 'wrong starting snapshot'; END IF; END $$;
SELECT dblink_exec('publisher','DO $publish$ BEGIN PERFORM plugin_test.publish_row_5(); END $publish$');
DO $$ BEGIN IF (SELECT count(*) FROM default__plugin.rows) <> 7 THEN RAISE EXCEPTION 'transaction snapshot changed'; END IF; END $$;
COMMIT;
DO $$ BEGIN IF (SELECT count(*) FROM default__plugin.rows) <> 8 THEN RAISE EXCEPTION 'next transaction retained the old snapshot'; END IF; END $$;
\echo ok - a transaction keeps its snapshot across a publication, and the next transaction sees the new row
SELECT dblink_disconnect('publisher');

-- ==== Cleanup =================================================================
DROP FOREIGN TABLE default__plugin.rows,default__plugin.unordered,default__plugin.merged;
DROP SERVER plugin_api;
\o
SELECT 'pg_data_proxy application API passed';
