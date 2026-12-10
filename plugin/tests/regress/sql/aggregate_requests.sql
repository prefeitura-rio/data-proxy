\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on

-- =============================================================================
-- aggregate_requests: the private rendering of aggregate requests and their finish step.
--
-- Proves:
--   * data_proxy.scan_aggregate gives an empty-result row of '0' for an ungrouped count.
--   * 16 invalid aggregate packets raise 22023: wrong operation, no aggregate, an extra key,
--     injected text, a wrong type, an unknown column, a text group key, a wrong predicate.
--   * A fallback-capable reader raises 22023 for an aggregate request ("single source").
--   * finish_aggregate keeps the exact digits of an average of two int64 maxima
--     (9223372036854775807), keeps the sign, and returns NULL for an empty average.
--   * finish_aggregate raises 42804 for a result of the wrong width, a negative count,
--     a NULL count, and a zero count with a value.
--
-- Needs:  the application fixture (data_proxy.scan_aggregate, agg_plugin_merged, finish_aggregate).
-- Output: each `ok - ...` line in expected/aggregate_requests.out is one passed group of checks.
-- =============================================================================

-- Silence query output. \echo labels still print, because \echo ignores \o.
\o /dev/null
SET client_min_messages=warning;

-- ==== Check: the empty-result contract ========================================
DO $$
DECLARE spec record;
BEGIN
  SELECT * INTO spec FROM data_proxy.scan_aggregate('{"operation":"aggregate","version":1,"group_by":[],"aggregates":[{"function":"count"}]}','{"id":"bigint"}');
  IF spec.empty_result IS DISTINCT FROM ARRAY['0']::text[] OR spec.group_by<>'' THEN RAISE EXCEPTION 'incorrect ungrouped contract'; END IF;
END
$$;
\echo ok - an ungrouped count has the empty result 0 and no group-by clause

-- ==== Check: invalid aggregate packets ========================================
-- Invalid functions, columns, aliases and row caps never become remote SQL.
DO $$
DECLARE packet jsonb;
BEGIN
  FOR packet IN SELECT value FROM jsonb_array_elements($json$[
    null,[],{}, {"operation":"scan","version":1,"group_by":[],"aggregates":[{"function":"count"}]},
    {"operation":"aggregate","version":1,"group_by":null,"aggregates":[{"function":"count"}]},
    {"operation":"aggregate","version":1,"group_by":[],"aggregates":[]},
    {"operation":"aggregate","version":1,"group_by":[],"aggregates":[{"function":"count"}],"limit":1},
    {"operation":"aggregate","version":1,"group_by":[],"aggregates":[{"function":"count);SELECT 1"}]},
    {"operation":"aggregate","version":1,"group_by":[],"aggregates":[{"function":"count","alias":"x);SELECT 1"}]},
    {"operation":"aggregate","version":1,"group_by":[],"aggregates":[{"function":"min","column":"flag","type":"boolean"}]},
    {"operation":"aggregate","version":1,"group_by":[],"aggregates":[{"function":"sum","column":"id","type":"numeric"}]},
    {"operation":"aggregate","version":1,"group_by":[],"aggregates":[{"function":"sum","column":"other","type":"bigint"}]},
    {"operation":"aggregate","version":1,"group_by":[],"aggregates":[{"function":"avg","column":"id);SELECT 1","type":"bigint"}]},
    {"operation":"aggregate","version":1,"group_by":[{"column":"name","type":"text"}],"aggregates":[{"function":"count"}]},
    {"operation":"aggregate","version":1,"group_by":[{"column":"id","type":"bigint","sql":"TRUE"}],"aggregates":[{"function":"count"}]},
    {"operation":"aggregate","version":1,"group_by":[],"aggregates":[{"function":"count"}],"predicates":[{"column":"flag","type":"bigint","operator":"eq","value":"1"}]}
  ]$json$::jsonb) LOOP
    PERFORM plugin_test.error(format('SELECT * FROM data_proxy.scan_aggregate(%L::jsonb,''{"id":"bigint","flag":"boolean","name":null}'')',packet),'22023');
  END LOOP;
END
$$;
\echo ok - 16 invalid aggregate packets raise 22023 and never become remote SQL


-- ==== Check: a fallback-capable reader ========================================
-- A fallback-capable reader cannot return partially aggregated source results.
SELECT plugin_test.authenticate('all');
SELECT plugin_test.error($q$SELECT * FROM data_proxy.agg_plugin_merged('{"operation":"aggregate","version":1,"group_by":[],"aggregates":[{"function":"count"}]}')$q$,'22023','single source');
\echo ok - an aggregate request to a merged source raises 22023 (single source only)


-- ==== Check: finishing an average =============================================
-- PostgreSQL numeric finalization preserves exact digits and NULL averages.
DO $$
DECLARE request jsonb := '{"operation":"aggregate","version":1,"group_by":[],"aggregates":[{"function":"avg","column":"id","type":"bigint"}]}';
  result text[];
  expected text;
BEGIN
  result := data_proxy.finish_aggregate(request,ARRAY['18446744073709551614','2']);
  SELECT avg(n)::text INTO expected FROM (VALUES ('9223372036854775807'::bigint),('9223372036854775807'::bigint)) rows(n);
  IF result[1] IS DISTINCT FROM expected THEN RAISE EXCEPTION 'average lost PostgreSQL digits or scale: % versus %',result[1],expected; END IF;
  result := data_proxy.finish_aggregate(request,ARRAY['-3','2']);
  SELECT avg(n)::text INTO expected FROM (VALUES (-1::bigint),(-2::bigint)) rows(n);
  IF result[1] IS DISTINCT FROM expected THEN RAISE EXCEPTION 'negative average digits changed'; END IF;
  result := data_proxy.finish_aggregate(request,ARRAY[NULL,'0']);
  IF result[1] IS NOT NULL THEN RAISE EXCEPTION 'empty average is not NULL'; END IF;
END
$$;
\echo ok - an average of two int64 maxima keeps every digit, a negative average keeps its sign, an empty average is NULL
SELECT plugin_test.error($q$SELECT data_proxy.finish_aggregate('{"group_by":[],"aggregates":[{"function":"avg"}]}',ARRAY['1'])$q$,'42804');
SELECT plugin_test.error($q$SELECT data_proxy.finish_aggregate('{"group_by":[],"aggregates":[{"function":"avg"}]}',ARRAY['1','-1'])$q$,'42804');
SELECT plugin_test.error($q$SELECT data_proxy.finish_aggregate('{"group_by":[],"aggregates":[{"function":"avg"}]}',ARRAY[NULL,'1'])$q$,'42804');
SELECT plugin_test.error($q$SELECT data_proxy.finish_aggregate('{"group_by":[],"aggregates":[{"function":"avg"}]}',ARRAY['1','0'])$q$,'42804');
\echo ok - a result of the wrong width, a negative count, a NULL count and a zero count with a value raise 42804
\o
SELECT 'pg_data_proxy aggregate request contracts passed';
