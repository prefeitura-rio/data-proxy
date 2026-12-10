\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on

-- =============================================================================
-- aggregate_application: aggregates over real DuckLake data equal the native table.
--
-- Proves, for default__plugin.aggregate_rows:
--   * 36 aggregate queries equal plugin_test.reference, and PostgreSQL aggregates remotely
--     only where the reader can: count, sum, avg, min, max, GROUP BY on id or flag, a
--     whole-row count, min and max of timestamps, sum, avg, min and max of numeric(18,2), text, numeric and timestamp group keys and WHERE on id go remote. DISTINCT,
--     FILTER, HAVING, min and max of text under the default collation, a key
--     with a COLLATE clause and WHERE on name stay local.
--   * A denied subject gets the native empty-input row (count 0, NULL sums) and no group.
--   * A pinned snapshot gives the historical result, and a forged filter header changes nothing.
--   * A generic plan rebinds its value, and the unit grant, the project, the schema scope
--     and the read permission apply to aggregates.
--   * 2100 groups arrive complete before ORDER BY and OFFSET. Two int64 maxima sum to
--     18446744073709551614 with the average 9223372036854775807, as in PostgreSQL.
--   * An aggregate transaction keeps its snapshot across a publication.
--
-- Needs:  the application fixture (setup.sql, context.sql). Subjects: all, restricted, denied.
-- Output: each `ok - ...` line in expected/aggregate_application.out is one passed group of checks.
-- Reading: `aggregate_rows(projection, suffix, remote)` compares the result with the native
--         table and requires an Aggregate node only when `remote` is false.
-- =============================================================================

-- Silence query output. \echo labels still print, because \echo ignores \o.
\o /dev/null
SET client_min_messages=warning;

-- ==== Fixture =================================================================
CREATE SERVER plugin_aggregate_api FOREIGN DATA WRAPPER pg_data_proxy;
CREATE FOREIGN TABLE default__plugin.aggregate_rows(id bigint,flag boolean,name text,amount numeric(18,2),payload jsonb,stamp timestamp)
SERVER plugin_aggregate_api OPTIONS(read_function 'data_proxy.read_plugin',aggregate_function 'data_proxy.agg_plugin',aggregation 'true');
GRANT SELECT ON default__plugin.aggregate_rows TO "user";
INSERT INTO plugin_test.reference VALUES(5,true,'published',5,NULL,NULL);

-- Helper: compare actual DuckLake aggregates with native PostgreSQL rows and plans.
CREATE FUNCTION plugin_test.aggregate_rows(projection text,suffix text DEFAULT '',remote boolean DEFAULT true) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE query text; actual jsonb; expected jsonb; plan jsonb;
BEGIN
  query:='SELECT ' || projection || ' FROM default__plugin.aggregate_rows ' || suffix;
  -- Rows with no ORDER BY arrive in any order, so compare them as a sorted set.
  EXECUTE 'SELECT jsonb_agg(to_jsonb(r) ORDER BY to_jsonb(r)::text) FROM (' || query || ') r' INTO actual;
  EXECUTE 'SELECT jsonb_agg(to_jsonb(r) ORDER BY to_jsonb(r)::text) FROM (' || replace(replace(query,'default__plugin.aggregate_rows','plugin_test.reference'),'aggregate_rows.*','reference.*') || ') r' INTO expected;
  IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION 'DuckLake aggregate differs for %: % versus %',query,actual,expected; END IF;
  EXECUTE 'EXPLAIN (FORMAT JSON) ' || query INTO plan;
  IF jsonb_path_exists(plan,'$.** ? (@."Node Type" == "Aggregate")')=remote THEN
    RAISE EXCEPTION 'wrong aggregate placement: %',plan;
  END IF;
END
$$;

-- ==== Check: results and placement ============================================
SELECT plugin_test.authenticate('all');
SET ROLE dp_api;
SELECT plugin_test.aggregate_rows('count(*),count(id),count(flag),sum(id),avg(id),min(id),max(id)');
SELECT plugin_test.aggregate_rows('count(aggregate_rows.*)');
SELECT plugin_test.aggregate_rows('count(aggregate_rows.*),count(*),sum(id)');
SELECT plugin_test.aggregate_rows('flag,count(aggregate_rows.*),sum(id)','GROUP BY flag ORDER BY flag NULLS LAST');
SELECT plugin_test.aggregate_rows('count(aggregate_rows.*)','WHERE id>0');
SELECT plugin_test.aggregate_rows('count(aggregate_rows.*)','WHERE id=42');
SELECT plugin_test.aggregate_rows('count(aggregate_rows.*),count(id)','WHERE id IS NULL');
SELECT plugin_test.aggregate_rows('count(DISTINCT aggregate_rows.*)','',false);
SELECT plugin_test.aggregate_rows('count(aggregate_rows.*) FILTER(WHERE flag)','',false);
SELECT plugin_test.aggregate_rows('count(aggregate_rows.*)','WHERE length(name)>0',false);
SELECT plugin_test.aggregate_rows('count(ROW(id,flag))','',false);
SELECT plugin_test.aggregate_rows('flag,count(*),count(id),sum(id),avg(id),min(id),max(id)','GROUP BY flag ORDER BY flag NULLS LAST');
SELECT plugin_test.aggregate_rows('count(*),sum(id),avg(id)','WHERE id>0');
SELECT plugin_test.aggregate_rows('count(*),sum(id),avg(id),min(id),max(id)','WHERE id=42');
SELECT plugin_test.aggregate_rows('count(*),count(id),sum(id),avg(id)','WHERE id IS NULL');
SELECT plugin_test.aggregate_rows('flag,id,count(*)','GROUP BY flag,id ORDER BY flag NULLS LAST,id NULLS LAST');
SELECT plugin_test.aggregate_rows('flag,count(*)','GROUP BY flag ORDER BY count(*) DESC,flag NULLS LAST LIMIT 1 OFFSET 1');
SELECT plugin_test.aggregate_rows('sum(id)','WHERE length(name)>0',false);
SELECT plugin_test.aggregate_rows('count(DISTINCT id)','',false);
SELECT plugin_test.aggregate_rows('count(*) FILTER(WHERE flag)','',false);
SELECT plugin_test.aggregate_rows('flag,count(*)','GROUP BY flag HAVING count(*)>1 ORDER BY flag NULLS LAST',false);
SELECT plugin_test.aggregate_rows('sum(amount),avg(amount),min(amount),max(amount),count(amount)');
SELECT plugin_test.aggregate_rows('amount,count(*)','GROUP BY amount');
SELECT plugin_test.aggregate_rows('flag,sum(amount),avg(amount)','GROUP BY flag');
SELECT plugin_test.aggregate_rows('sum(amount),min(amount)','WHERE id=-1');
SELECT plugin_test.aggregate_rows('sum(amount),avg(amount),min(amount),max(amount)','WHERE id=2');
SELECT plugin_test.aggregate_rows('min(stamp),max(stamp)');
SELECT plugin_test.aggregate_rows('count(stamp),count(name)');
SELECT plugin_test.aggregate_rows('min(stamp),max(stamp),count(*)','WHERE id>1');
SELECT plugin_test.aggregate_rows('flag,min(stamp),max(stamp)','GROUP BY flag ORDER BY flag NULLS LAST');
SELECT plugin_test.aggregate_rows('min(stamp)','WHERE id=-1');
SELECT plugin_test.aggregate_rows('name,count(*)','GROUP BY name ORDER BY name COLLATE "C"',false);
SELECT plugin_test.aggregate_rows('name,count(*),min(id)','GROUP BY name');
SELECT plugin_test.aggregate_rows('stamp,count(*)','GROUP BY stamp');
SELECT plugin_test.aggregate_rows('name,flag,count(*)','GROUP BY name,flag');
SELECT plugin_test.aggregate_rows('min(name),max(name)','',false);
\echo ok - 36 aggregate queries equal the native table, and each stays remote or local as expected


-- ==== Check: a denied subject =================================================
-- A denied ungrouped aggregate retains the native empty-input row.
RESET ROLE;
SELECT plugin_test.authenticate('denied');
SET ROLE dp_api;
DO $$
DECLARE row record;
BEGIN
  SELECT count(aggregate_rows.*) AS n,count(*) AS all_rows,count(id) AS ids,sum(id) AS total,avg(id) AS average,min(id) AS smallest,max(id) AS largest INTO row FROM default__plugin.aggregate_rows;
  IF row.n<>0 OR row.all_rows<>0 OR row.ids<>0 OR row.total IS NOT NULL OR row.average IS NOT NULL OR row.smallest IS NOT NULL OR row.largest IS NOT NULL THEN
    RAISE EXCEPTION 'denied aggregate returned incorrect empty-input values: %',row;
  END IF;
  IF EXISTS(SELECT flag,count(*) FROM default__plugin.aggregate_rows GROUP BY flag) THEN RAISE EXCEPTION 'denied grouped aggregate returned a group'; END IF;
END
$$;
\echo ok - a denied subject gets count 0 and NULL sums, and no group
RESET ROLE;
SELECT plugin_test.authenticate('all');

-- ==== Check: a pinned snapshot ================================================
-- Pinned aggregates use the approved historical snapshot and retain exact types.
SELECT set_config('request.headers',jsonb_build_object('x-ducklake-snapshot',(SELECT id::text FROM plugin_test.snapshots WHERE name='first'),'x-ducklake-filter','{"where":"FALSE","limit":1}')::text,false);
SET ROLE dp_api;
DO $$
DECLARE n bigint; total numeric; mean numeric;
BEGIN
  SELECT count(*),sum(id),avg(id) INTO n,total,mean FROM default__plugin.aggregate_rows;
  IF n<>3 OR total<>6 OR mean<>2.0000000000000000 THEN RAISE EXCEPTION 'pinned aggregate or forged header changed: %,%,%',n,total,mean; END IF;
END
$$;
\echo ok - a pinned snapshot gives count 3, sum 6 and average 2, and a forged filter header changes nothing
RESET ROLE;
SET request.headers='{}';


-- ==== Check: generic plans, grants and scope ==================================
-- Generic aggregate plans rebind input values and the current unit grant.
SET plan_cache_mode=force_generic_plan;
PREPARE aggregate_subject(bigint) AS SELECT count(*) AS n,count(aggregate_rows.*) AS whole_rows,sum(id) AS total FROM default__plugin.aggregate_rows WHERE id>$1;
SET ROLE dp_api;
DO $$
DECLARE row record;
BEGIN
  EXECUTE 'EXECUTE aggregate_subject(0)' INTO row;
  IF row.n<>6 OR row.whole_rows IS DISTINCT FROM row.n OR row.total<>(9223372036854775807::numeric+15) THEN RAISE EXCEPTION 'generic aggregate did not bind its first value: %',row; END IF;
  EXECUTE 'EXECUTE aggregate_subject(9223372036854775807)' INTO row;
  IF row.n<>0 OR row.whole_rows IS DISTINCT FROM row.n OR row.total IS NOT NULL THEN RAISE EXCEPTION 'generic aggregate retained values'; END IF;
END
$$;
\echo ok - a generic aggregate rebinds its value: 6 rows above 0, none above the int64 maximum
RESET ROLE;
SELECT plugin_test.authenticate('restricted');
SET ROLE dp_api;
DO $$ DECLARE row record; BEGIN
  EXECUTE 'EXECUTE aggregate_subject(0)' INTO row;
  IF row.n<>1 OR row.whole_rows IS DISTINCT FROM row.n OR row.total<>1 THEN RAISE EXCEPTION 'aggregate expanded a unit grant: %',row; END IF;
END $$;
\echo ok - subject restricted aggregates only row 1
RESET ROLE;
SELECT plugin_test.authenticate('all','dp_api','other',',*,');
SET ROLE dp_api;
DO $$ DECLARE row record; BEGIN
  EXECUTE 'EXECUTE aggregate_subject(0)' INTO row;
  IF row.n<>0 OR row.whole_rows IS DISTINCT FROM row.n OR row.total IS NOT NULL THEN RAISE EXCEPTION 'aggregate escaped its project'; END IF;
END $$;
RESET ROLE;
SELECT plugin_test.authenticate('all','dp_policy');
SET ROLE dp_policy;
SELECT plugin_test.error('SELECT count(*) FROM default__plugin.aggregate_rows','42501');
RESET ROLE;
SELECT plugin_test.authenticate('all','dp_api','default',',default__other,');
SET ROLE dp_api;
DO $$ BEGIN IF (SELECT count(*) FROM default__plugin.aggregate_rows)<>0 THEN RAISE EXCEPTION 'aggregate escaped its schema'; END IF; END $$;
\echo ok - another project, dp_policy (42501) and another schema scope aggregate nothing
RESET ROLE;
SELECT plugin_test.authenticate('all');
DEALLOCATE aggregate_subject;
RESET plan_cache_mode;


-- ==== Check: complete groups and int64 sums ===================================
-- Complete groups must reach PostgreSQL before aggregate ordering and pagination.
SELECT plugin_test.publish_many_groups();
INSERT INTO plugin_test.reference SELECT 10000+n,n%2=0,'group-'||n::text,0,NULL,NULL FROM generate_series(1,2100) n;
-- A second bigint maximum row makes sum(id) leave the bigint range. DuckDB sums into HUGEINT, and PostgreSQL into numeric.
SELECT plugin_test.publish_boundary_row(9223372036854775807);
INSERT INTO plugin_test.reference VALUES(9223372036854775807,true,'boundary',9.0,NULL,NULL);
SET ROLE dp_api;
SELECT plugin_test.aggregate_rows('sum(id),avg(id),min(id),max(id),count(*),count(id)');
SELECT plugin_test.aggregate_rows('flag,sum(id),avg(id),count(*)','GROUP BY flag ORDER BY flag NULLS LAST');
SELECT plugin_test.aggregate_rows('sum(id)','WHERE id>=9223372036854775807');
DO $$
DECLARE total numeric; mean numeric; reference_total numeric;
BEGIN
  SELECT sum(id),avg(id) INTO total,mean FROM default__plugin.aggregate_rows WHERE id>=9223372036854775807;
  SELECT sum(id) INTO reference_total FROM plugin_test.reference WHERE id>=9223372036854775807;
  IF total IS DISTINCT FROM 18446744073709551614::numeric OR total IS DISTINCT FROM reference_total OR mean IS DISTINCT FROM 9223372036854775807::numeric THEN
    RAISE EXCEPTION 'two bigint maximum rows summed to % with average %, native %',total,mean,reference_total;
  END IF;
END
$$;
\echo ok - two int64 maxima sum to 18446744073709551614 with the average 9223372036854775807, as in PostgreSQL
RESET ROLE;
SET ROLE dp_api;
SET work_mem='64kB';
SELECT plugin_test.aggregate_rows('id,count(*),sum(id),avg(id)','GROUP BY id ORDER BY count(*) DESC,id NULLS LAST LIMIT 3 OFFSET 2000');
SELECT plugin_test.aggregate_rows('flag,sum(id),avg(id)','GROUP BY flag ORDER BY flag NULLS LAST');
RESET work_mem;
RESET ROLE;
\echo ok - 2100 groups arrive complete before ORDER BY and OFFSET, also at work_mem 64kB

-- ==== Check: a transaction keeps its snapshot =================================
-- Aggregate readers retain one transaction snapshot across concurrent publication.
SELECT dblink_connect('aggregate_publisher','dbname=pg_data_proxy_regress host=127.0.0.1 port='||current_setting('port')||' user=test password=test');
BEGIN;
DO $$ BEGIN IF (SELECT count(*) FROM default__plugin.aggregate_rows)<>2109 THEN RAISE EXCEPTION 'wrong aggregate snapshot start'; END IF; END $$;
SELECT dblink_exec('aggregate_publisher','DO $publish$ BEGIN PERFORM plugin_test.publish_row_5(); END $publish$');
DO $$ BEGIN IF (SELECT count(*) FROM default__plugin.aggregate_rows)<>2109 THEN RAISE EXCEPTION 'aggregate snapshot changed during the transaction'; END IF; END $$;
COMMIT;
DO $$ BEGIN IF (SELECT count(*) FROM default__plugin.aggregate_rows)<>2110 THEN RAISE EXCEPTION 'aggregate retained an expired transaction snapshot'; END IF; END $$;
\echo ok - an aggregate transaction keeps its snapshot across a publication, and the next one sees the new row
SELECT dblink_disconnect('aggregate_publisher');

-- ==== Cleanup =================================================================
DROP FOREIGN TABLE default__plugin.aggregate_rows;
DROP SERVER plugin_aggregate_api;
\o
SELECT 'pg_data_proxy DuckLake aggregates passed';
