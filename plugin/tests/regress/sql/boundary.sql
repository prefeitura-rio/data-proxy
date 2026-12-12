\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on

-- =============================================================================
-- boundary: every read path gives the same rows to the same caller.
--
-- One caller is observed through six paths: the foreign table scan, count(*) and count(row),
-- the grouped aggregate, the direct scan reader and the direct aggregate reader. Each result
-- must equal an expected value that is computed without any reader, from plugin_test.boundary_mirror.
--
-- Proves:
--   * Subject all sees every row. Subject restricted sees only id = 1. A denied subject,
--     another project, a project wildcard and another schema scope see nothing.
--   * A role without read permission fails on every path with 42501 and leaks no row.
--   * A pinned snapshot applies to every path. A forged filter header changes nothing.
--   * A publication between a count and a page cannot change the rows of the same
--     transaction. The next transaction reads the new snapshot.
--   * A pinned snapshot survives later publications on every path.
--
-- Needs:  the application fixture. The boundary_mirror table mirrors the reference table
--         plus the row id 5 that the earlier tests published.
-- Output: each `ok - ...` line in expected/boundary.out is one passed group of checks.
-- Reading: `boundary(label, filter)` compares the six paths with the expected rows that
--         the SQL filter selects from the mirror.
-- =============================================================================

-- Silence query output. \echo labels still print, because \echo ignores \o.
\o /dev/null
SET client_min_messages = warning;

-- ==== Fixture =================================================================
CREATE SERVER plugin_boundary FOREIGN DATA WRAPPER pg_data_proxy;
CREATE FOREIGN TABLE default__plugin.boundary_rows(id bigint, flag boolean, name text, amount numeric, payload jsonb, stamp timestamp)
SERVER plugin_boundary OPTIONS (read_function 'data_proxy.read_plugin', aggregate_function 'data_proxy.agg_plugin', aggregation 'true');
GRANT SELECT ON default__plugin.boundary_rows TO "user";

-- The earlier cases publish id 5 into the source. The native reference holds it once.
-- The mirror copies the reference and adds row 5, so the expected rows stay independent of every reader.
CREATE TABLE plugin_test.boundary_mirror(id bigint, flag boolean, name text);
GRANT SELECT ON plugin_test.boundary_mirror TO "user";
CREATE FUNCTION plugin_test.boundary_sync() RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  TRUNCATE plugin_test.boundary_mirror;
  INSERT INTO plugin_test.boundary_mirror SELECT id, flag, name FROM plugin_test.reference;
  -- The application case and the aggregate case each published id 5 into the source.
  INSERT INTO plugin_test.boundary_mirror VALUES (5, true, 'published');
END $$;
SELECT plugin_test.boundary_sync();

-- Helper: the expected result of a caller, computed from the mirror with a text predicate.
-- No reader runs here.
CREATE FUNCTION plugin_test.boundary_expected(p_filter text) RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE result jsonb;
BEGIN
  EXECUTE format($q$SELECT jsonb_build_object(
      'ids', coalesce(jsonb_agg(id ORDER BY id NULLS LAST), '[]'),
      'rows', count(*), 'non_null', count(id), 'total', sum(id),
      'groups', coalesce((SELECT jsonb_object_agg(coalesce(flag::text, 'null'), n) FROM (
        SELECT flag, count(*) AS n FROM plugin_test.boundary_mirror WHERE %1$s GROUP BY flag) g), '{}'))
    FROM plugin_test.boundary_mirror WHERE %1$s$q$, p_filter) INTO result;
  RETURN result;
END $$;

-- Helper: observe the current caller through every path.
CREATE FUNCTION plugin_test.boundary_observed() RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE
  ids jsonb; whole bigint; star bigint; non_null bigint; total numeric; groups jsonb;
  reader_ids jsonb; aggregate_rows jsonb; aggregate_count text; aggregate_total text;
BEGIN
  SELECT coalesce(jsonb_agg(id ORDER BY id NULLS LAST), '[]') INTO ids FROM default__plugin.boundary_rows;
  SELECT count(t.*), count(*), count(id), sum(id) INTO whole, star, non_null, total FROM default__plugin.boundary_rows t;
  SELECT coalesce(jsonb_object_agg(coalesce(flag::text, 'null'), n), '{}') INTO groups FROM (
    SELECT flag, count(*) AS n FROM default__plugin.boundary_rows GROUP BY flag) g;
  SELECT coalesce(jsonb_agg(id ORDER BY id NULLS LAST), '[]') INTO reader_ids
    FROM data_proxy.read_plugin('{"operation":"scan","version":4}');
  SELECT result INTO aggregate_rows FROM (
    SELECT to_jsonb(r.result) AS result FROM data_proxy.agg_plugin(
      '{"operation":"aggregate","version":4,"group_by":[],"aggregates":[{"function":"count"},{"function":"sum","column":"id","type":"bigint"}]}') r) q;
  IF whole IS DISTINCT FROM star THEN
    RAISE EXCEPTION 'whole-row count % differs from count(*) %', whole, star;
  END IF;
  RETURN jsonb_build_object('ids', ids, 'rows', star, 'non_null', non_null, 'total', total, 'groups', groups,
    'reader_ids', reader_ids, 'reader_aggregate', aggregate_rows);
END $$;

-- Helper: require equal results from the foreign scan, its counts, its aggregates and both readers called directly.
CREATE FUNCTION plugin_test.boundary(p_label text, p_filter text) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
  expected jsonb := plugin_test.boundary_expected(p_filter);
  observed jsonb := plugin_test.boundary_observed();
  reader_total text := observed #>> '{reader_aggregate,1}';
BEGIN
  IF observed -> 'ids' IS DISTINCT FROM expected -> 'ids' THEN
    RAISE EXCEPTION '[%] scan ids differ: % versus %', p_label, observed -> 'ids', expected -> 'ids';
  END IF;
  IF (observed ->> 'rows')::bigint IS DISTINCT FROM (expected ->> 'rows')::bigint THEN
    RAISE EXCEPTION '[%] count differs: % versus %', p_label, observed ->> 'rows', expected ->> 'rows';
  END IF;
  IF (observed ->> 'non_null')::bigint IS DISTINCT FROM (expected ->> 'non_null')::bigint THEN
    RAISE EXCEPTION '[%] count(id) differs: % versus %', p_label, observed ->> 'non_null', expected ->> 'non_null';
  END IF;
  IF (observed ->> 'total')::numeric IS DISTINCT FROM (expected ->> 'total')::numeric THEN
    RAISE EXCEPTION '[%] sum differs: % versus %', p_label, observed ->> 'total', expected ->> 'total';
  END IF;
  IF observed -> 'groups' IS DISTINCT FROM expected -> 'groups' THEN
    RAISE EXCEPTION '[%] groups differ: % versus %', p_label, observed -> 'groups', expected -> 'groups';
  END IF;
  IF observed -> 'reader_ids' IS DISTINCT FROM expected -> 'ids' THEN
    RAISE EXCEPTION '[%] direct scan reader differs: % versus %', p_label, observed -> 'reader_ids', expected -> 'ids';
  END IF;
  IF (observed #>> '{reader_aggregate,0}')::bigint IS DISTINCT FROM (expected ->> 'rows')::bigint THEN
    RAISE EXCEPTION '[%] direct aggregate reader count differs: % versus %', p_label, observed -> 'reader_aggregate', expected ->> 'rows';
  END IF;
  IF reader_total IS DISTINCT FROM (expected ->> 'total') THEN
    RAISE EXCEPTION '[%] direct aggregate reader sum differs: % versus %', p_label, reader_total, expected ->> 'total';
  END IF;
END $$;
GRANT EXECUTE ON FUNCTION plugin_test.boundary_expected(text), plugin_test.boundary_observed(), plugin_test.boundary(text,text) TO "user";


-- ==== Check: one caller, every path ===========================================
-- The same subject, project and scope see the same rows through every path.
SELECT plugin_test.authenticate('all');
SET ROLE dp_api;
SELECT plugin_test.boundary('all', 'true');
RESET ROLE;
SELECT plugin_test.authenticate('restricted');
SET ROLE dp_api;
SELECT plugin_test.boundary('restricted unit grant', 'id = 1');
RESET ROLE;
SELECT plugin_test.authenticate('denied');
SET ROLE dp_api;
SELECT plugin_test.boundary('denied subject', 'false');
RESET ROLE;
SELECT plugin_test.authenticate('all', 'dp_api', 'other', ',other__plugin,');
SET ROLE dp_api;
SELECT plugin_test.boundary('other project', 'false');
RESET ROLE;
SELECT plugin_test.authenticate('all', 'dp_api', 'other', ',*,');
SET ROLE dp_api;
SELECT plugin_test.boundary('project wildcard', 'false');
RESET ROLE;
SELECT plugin_test.authenticate('all', 'dp_api', 'default', ',default__other,');
SET ROLE dp_api;
SELECT plugin_test.boundary('other schema', 'false');
RESET ROLE;
\echo ok - the 6 paths agree for subject all, restricted (id 1), denied, another project, a project wildcard and another schema scope


-- ==== Check: a role without read permission ===================================
-- A role without read permission fails on every path with the same SQLSTATE, and no path leaks a row.
SELECT plugin_test.authenticate('all', 'dp_policy');
SET ROLE dp_policy;
SELECT plugin_test.error('SELECT count(*) FROM default__plugin.boundary_rows', '42501');
SELECT plugin_test.error('SELECT count(t.*) FROM default__plugin.boundary_rows t', '42501');
SELECT plugin_test.error('SELECT flag, count(*) FROM default__plugin.boundary_rows GROUP BY flag', '42501');
SELECT plugin_test.error($q$SELECT * FROM data_proxy.read_plugin('{"operation":"scan","version":4}')$q$, '42501');
SELECT plugin_test.error($q$SELECT * FROM data_proxy.agg_plugin('{"operation":"aggregate","version":4,"group_by":[],"aggregates":[{"function":"count"}]}')$q$, '42501');
RESET ROLE;
\echo ok - dp_policy gets 42501 on a count, a whole-row count, a group-by, the scan reader and the aggregate reader


-- ==== Check: a pinned snapshot ================================================
-- A pinned snapshot applies to every path, and a forged filter header never widens or narrows a result.
SELECT plugin_test.authenticate('all');
SELECT set_config('request.headers', jsonb_build_object('x-ducklake-snapshot', (SELECT id::text FROM plugin_test.snapshots WHERE name = 'first'),
  'x-ducklake-filter', '{"where":"FALSE","limit":1}')::text, false);
SET ROLE dp_api;
SELECT plugin_test.boundary('pinned first snapshot', 'id IN (1, 2, 3)');
RESET ROLE;
SELECT plugin_test.authenticate('restricted');
SET ROLE dp_api;
SELECT plugin_test.boundary('pinned snapshot with a unit grant', 'id = 1');
RESET ROLE;
SELECT plugin_test.authenticate('denied');
SET ROLE dp_api;
SELECT plugin_test.boundary('pinned snapshot for a denied subject', 'false');
RESET ROLE;
\echo ok - a pinned first snapshot gives rows 1 to 3 on every path, also with a forged filter header, a unit grant and a denied subject
SET request.headers = '{}';


-- ==== Check: a publication inside one transaction =============================
-- A publication between a count and a page cannot change the rows of the same request transaction.
-- The count, the page, the grouped aggregate and the direct reader all read the transaction's snapshot.
SELECT plugin_test.authenticate('all');
SELECT dblink_connect('boundary_publisher', 'dbname=pg_data_proxy_regress host=127.0.0.1 port=' || current_setting('port') || ' user=test password=test');
CREATE FUNCTION plugin_test.boundary_page() RETURNS jsonb LANGUAGE sql AS $$
  SELECT jsonb_build_object(
    'count', (SELECT count(*) FROM default__plugin.boundary_rows),
    'page', (SELECT coalesce(jsonb_agg(id), '[]') FROM (SELECT id FROM default__plugin.boundary_rows ORDER BY id NULLS LAST LIMIT 4 OFFSET 2) p),
    'groups', (SELECT coalesce(jsonb_object_agg(coalesce(flag::text, 'null'), n), '{}') FROM (SELECT flag, count(*) AS n FROM default__plugin.boundary_rows GROUP BY flag) g),
    'reader', (SELECT count(*) FROM data_proxy.read_plugin('{"operation":"scan","version":4}')))
$$;
GRANT EXECUTE ON FUNCTION plugin_test.boundary_page() TO "user";
CREATE TEMP TABLE boundary_before(result jsonb);
GRANT ALL ON boundary_before TO PUBLIC;
SET ROLE dp_api;
BEGIN;
INSERT INTO boundary_before SELECT plugin_test.boundary_page();
RESET ROLE;
SELECT dblink_exec('boundary_publisher', 'DO $publish$ BEGIN PERFORM plugin_test.publish_boundary_row(6); END $publish$');
SET ROLE dp_api;
DO $$
DECLARE before jsonb := (SELECT result FROM boundary_before); after jsonb := plugin_test.boundary_page();
BEGIN
  IF after IS DISTINCT FROM before THEN
    RAISE EXCEPTION 'a publication changed the count and page of one transaction: % versus %', before, after;
  END IF;
  IF (before ->> 'count')::bigint IS DISTINCT FROM (before ->> 'reader')::bigint THEN
    RAISE EXCEPTION 'count and direct reader disagree inside one transaction: %', before;
  END IF;
END $$;
COMMIT;
DO $$
DECLARE latest jsonb := plugin_test.boundary_page(); before jsonb := (SELECT result FROM boundary_before);
BEGIN
  IF (latest ->> 'count')::bigint <> (before ->> 'count')::bigint + 1 OR (latest ->> 'reader')::bigint <> (before ->> 'reader')::bigint + 1 THEN
    RAISE EXCEPTION 'the next transaction did not read the published snapshot: % versus %', before, latest;
  END IF;
END $$;
RESET ROLE;
\echo ok - a publication inside one transaction changes neither the count, the page, the groups nor the direct reader
\echo ok - the next transaction reads the published row


-- ==== Check: a pinned snapshot survives publications ==========================
-- A snapshot pinned by header survives later publications on every path, including count and page.
SELECT plugin_test.authenticate('all');
SELECT set_config('request.headers', jsonb_build_object('x-ducklake-snapshot', (SELECT id::text FROM plugin_test.snapshots WHERE name = 'first'))::text, false);
SET ROLE dp_api;
SELECT plugin_test.boundary('pinned before publication', 'id IN (1, 2, 3)');
RESET ROLE;
SELECT dblink_exec('boundary_publisher', 'DO $publish$ BEGIN PERFORM plugin_test.publish_boundary_row(7); END $publish$');
INSERT INTO plugin_test.boundary_mirror VALUES (6, true, 'boundary'), (7, true, 'boundary');
SET ROLE dp_api;
SELECT plugin_test.boundary('pinned after publication', 'id IN (1, 2, 3)');
RESET ROLE;
SET request.headers = '{}';
SELECT plugin_test.authenticate('all');
SET ROLE dp_api;
SELECT plugin_test.boundary('latest after publication', 'true');
RESET ROLE;
\echo ok - a pinned snapshot gives the same rows before and after a publication, and the latest read includes rows 6 and 7

-- ==== Cleanup =================================================================

SELECT dblink_disconnect('boundary_publisher');
DROP FUNCTION plugin_test.boundary_page();
DROP FUNCTION plugin_test.boundary(text, text), plugin_test.boundary_observed(), plugin_test.boundary_expected(text);
DROP FOREIGN TABLE default__plugin.boundary_rows;
DROP SERVER plugin_boundary;
\o
SELECT 'pg_data_proxy trusted boundary passed';
