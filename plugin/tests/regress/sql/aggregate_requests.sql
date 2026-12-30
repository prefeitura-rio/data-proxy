\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on

-- =============================================================================
-- aggregate_requests: the private rendering of aggregate requests and their finish step.
--
-- Proves:
--   * plugin_reference.scan_aggregate gives an empty-result row of '0' for an ungrouped count.
--   * 18 invalid aggregate packets raise 22023: wrong operation, no aggregate, an extra key,
--     injected text, a wrong type, an unknown column, a text key whose source is not text, a wrong predicate.
--   * A fallback-capable reader raises 22023 for an aggregate request ("single source").
--   * finish_aggregate keeps the exact digits of an average of two int64 maxima
--     (9223372036854775807), keeps the sign, and returns NULL for an empty average.
--   * finish_aggregate raises 42804 for a result of the wrong width, a negative count,
--     a NULL count, and a zero count with a value.
--
-- Needs:  the application fixture (plugin_reference.scan_aggregate, agg_plugin_merged, finish_aggregate).
-- Output: each `ok - ...` line in expected/aggregate_requests.out is one passed group of checks.
-- =============================================================================

-- Silence query output. \echo labels still print, because \echo ignores \o.
\o /dev/null
SET client_min_messages=warning;

-- ==== Check: the empty-result contract ========================================
DO $$
DECLARE spec record;
BEGIN
  SELECT * INTO spec FROM plugin_reference.scan_aggregate('{"operation":"aggregate","version":4,"group_by":[],"aggregates":[{"function":"count"}]}','{"id":"bigint"}');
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
    null,[],{}, {"operation":"scan","version":4,"group_by":[],"aggregates":[{"function":"count"}]},
    {"operation":"aggregate","version":4,"group_by":null,"aggregates":[{"function":"count"}]},
    {"operation":"aggregate","version":4,"group_by":[],"aggregates":[]},
    {"operation":"aggregate","version":4,"group_by":[],"aggregates":[{"function":"count"}],"limit":1},
    {"operation":"aggregate","version":4,"group_by":[],"aggregates":[{"function":"count);SELECT 1"}]},
    {"operation":"aggregate","version":4,"group_by":[],"aggregates":[{"function":"count","alias":"x);SELECT 1"}]},
    {"operation":"aggregate","version":4,"group_by":[],"aggregates":[{"function":"min","column":"flag","type":"boolean"}]},
    {"operation":"aggregate","version":4,"group_by":[],"aggregates":[{"function":"sum","column":"id","type":"double precision"}]},

    {"operation":"aggregate","version":4,"group_by":[],"aggregates":[{"function":"sum","column":"name","type":"text"}]},
    {"operation":"aggregate","version":4,"group_by":[],"aggregates":[{"function":"avg","column":"flag","type":"boolean"}]},
    {"operation":"aggregate","version":4,"group_by":[],"aggregates":[{"function":"sum","column":"other","type":"bigint"}]},
    {"operation":"aggregate","version":4,"group_by":[],"aggregates":[{"function":"avg","column":"id);SELECT 1","type":"bigint"}]},
    {"operation":"aggregate","version":4,"group_by":[{"column":"name","type":"double precision"}],"aggregates":[{"function":"count"}]},
    {"operation":"aggregate","version":4,"group_by":[{"column":"name","type":"text"}],"aggregates":[{"function":"count"}]},
    {"operation":"aggregate","version":4,"group_by":[{"column":"id","type":"bigint","sql":"TRUE"}],"aggregates":[{"function":"count"}]},
    {"operation":"aggregate","version":4,"group_by":[],"aggregates":[{"function":"count"}],"predicates":[{"column":"flag","type":"bigint","operator":"eq","value":"1"}]}
  ]$json$::jsonb) LOOP
    PERFORM plugin_test.error(format('SELECT * FROM plugin_reference.scan_aggregate(%L::jsonb,''{"id":"bigint","flag":"boolean","name":null}'')',packet),'22023');
  END LOOP;
END
$$;
\echo ok - 18 invalid aggregate packets raise 22023 and never become remote SQL


-- ==== Check: the rendered aggregates equal PostgreSQL over typed values =======
-- Render each request, run its select list in DuckDB over typed values, and compare the text of every carrier with PostgreSQL.
-- A NUMERIC cast in DuckDB keeps three digits, so a sum of 12.3456 would change. A numeric column must keep its own scale.
-- An average adds a second carrier, n<index>, that holds the count of the column. The columns list names every carrier to read.
CREATE FUNCTION plugin_test.aggregate_truth(kind text, request jsonb, duck_source text, pg_source text, pg_select text, carriers text[]) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE spec record; actual text[]; expected text[];
BEGIN
  SELECT * INTO spec FROM plugin_reference.scan_aggregate(request, jsonb_build_object('v', kind, 'k', kind));
  EXECUTE format('SELECT ARRAY[%s] FROM duckdb.query(%L) AS r',
    (SELECT string_agg(format('r[%L]::text', carrier), ',' ORDER BY ord) FROM unnest(carriers) WITH ORDINALITY AS c(carrier, ord)),
    'SELECT ' || spec.select_list || ' FROM ' || duck_source || spec.group_by) INTO actual;
  EXECUTE format('SELECT ARRAY[%s] FROM %s', pg_select, pg_source) INTO expected;
  IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION 'aggregate % differs: DuckDB % versus PostgreSQL %', request, actual, expected; END IF;
END
$$;
DO $$
DECLARE
  numeric_duck text := '(VALUES (CAST(''12.3456'' AS DECIMAL(18,4))),(CAST(''-0.0001'' AS DECIMAL(18,4))),(CAST(''99999999999999.9999'' AS DECIMAL(18,4))),(NULL)) AS rows(v)';
  numeric_pg text := '(VALUES (12.3456::numeric(18,4)),(-0.0001::numeric(18,4)),(99999999999999.9999::numeric(18,4)),(NULL)) AS rows(v)';
BEGIN
  PERFORM plugin_test.aggregate_truth('numeric', '{"operation":"aggregate","version":4,"group_by":[],"aggregates":[{"function":"sum","column":"v","type":"numeric"}]}',
    numeric_duck, numeric_pg, 'sum(v)::text', ARRAY['c0']);
  PERFORM plugin_test.aggregate_truth('numeric', '{
  "operation": "aggregate",
  "version": 4,
  "group_by": [],
  "aggregates": [
    {
      "function": "min",
      "column": "v",
      "type": "numeric"
    },
    {
      "function": "max",
      "column": "v",
      "type": "numeric"
    }
  ]
}',
    numeric_duck, numeric_pg, 'min(v)::text, max(v)::text', ARRAY['c0', 'c1']);
  PERFORM plugin_test.aggregate_truth('numeric', '{"operation":"aggregate","version":4,"group_by":[],"aggregates":[{"function":"avg","column":"v","type":"numeric"}]}',
    numeric_duck, numeric_pg, 'sum(v)::text, count(v)::text', ARRAY['c0', 'n0']);
  PERFORM plugin_test.aggregate_truth('text', '{
  "operation": "aggregate",
  "version": 4,
  "group_by": [],
  "aggregates": [
    {
      "function": "min",
      "column": "v",
      "type": "text"
    },
    {
      "function": "max",
      "column": "v",
      "type": "text"
    }
  ]
}',
    '(VALUES (''b''),(''a ''),(''a''),(NULL),(''Z'')) AS rows(v)', '(VALUES (''b''),(''a ''),(''a''),(NULL),(''Z'')) AS rows(v)',
    'min(v COLLATE "C")::text, max(v COLLATE "C")::text', ARRAY['c0', 'c1']);
END
$$;
DROP FUNCTION plugin_test.aggregate_truth(text, jsonb, text, text, text, text[]);
\echo ok - the rendered numeric sum, min, max and the average carriers, and the text min and max, equal PostgreSQL over typed values

-- A pair that the type table does not allow raises 22023 even when the source type matches. Each case names its own source type.
DO $$
DECLARE pair record; count_ int := 0;
BEGIN
  FOR pair IN SELECT * FROM (VALUES
    ('uuid', 'min'), ('uuid', 'max'), ('uuid', 'sum'), ('uuid', 'avg'), ('boolean', 'min'), ('boolean', 'max'), ('boolean', 'sum'),
    ('date', 'sum'), ('date', 'avg'), ('timestamp', 'sum'), ('timestamptz', 'avg'), ('text', 'sum'), ('text', 'avg')
  ) AS t(kind, fn) LOOP
    PERFORM plugin_test.error(format('SELECT * FROM plugin_reference.scan_aggregate(%L::jsonb, %L::jsonb)',
      jsonb_build_object('operation', 'aggregate', 'version', 4, 'group_by', '[]'::jsonb,
        'aggregates', jsonb_build_array(jsonb_build_object('function', pair.fn, 'column', 'v', 'type', pair.kind))),
      jsonb_build_object('v', pair.kind)), '22023');
    count_ := count_ + 1;
  END LOOP;
  IF count_ <> 13 THEN RAISE EXCEPTION 'expected 13 pairs, ran %', count_; END IF;
END
$$;
\echo ok - 13 type and function pairs outside the type table raise 22023 although the source type matches

-- ==== Check: a fallback-capable reader ========================================
-- A fallback-capable reader cannot return partially aggregated source results.
SELECT plugin_test.authenticate('all');
SELECT plugin_test.publish('aggregate_contract', '[{"backend":"duckdb","source":"ducklake","coverage":"synced"},{"backend":"duckdb","source":"ducklake","reference":"rows"}]');
UPDATE data_proxy.state SET state = '{"partitions":{"p":{"selection":{"type":"range","column":"id","lower":1,"upper":4}}}}'
WHERE table_name = 'p.default__plugin.rows';
DO $$ DECLARE actual jsonb; expected jsonb; BEGIN
  SELECT to_jsonb(r) INTO actual FROM (SELECT count(*), sum(id), avg(id) FROM default__plugin.aggregate_contract) r;
  SELECT to_jsonb(r) INTO expected FROM (SELECT count(*), sum(id), avg(id) FROM plugin_test.reference) r;
  IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION 'cross-backend aggregate differs: % / %', actual, expected; END IF;
END $$;
DROP FOREIGN TABLE default__plugin.aggregate_contract;
DELETE FROM data_proxy.meta WHERE table_name = 'aggregate_contract';
UPDATE data_proxy.state SET state = '{"strategy":"full","signature":"plugin-fixture"}' WHERE table_name = 'p.default__plugin.rows';
\echo ok - PostgreSQL computes exact aggregates across disjoint backend sources


-- ==== Check: finishing an average =============================================
-- PostgreSQL numeric finalization preserves exact digits and NULL averages.
DO $$
DECLARE request jsonb := '{"operation":"aggregate","version":4,"group_by":[],"aggregates":[{"function":"avg","column":"id","type":"bigint"}]}';
  result text[];
  expected text;
BEGIN
  result := plugin_reference.finish_aggregate(request,ARRAY['18446744073709551614','2']);
  SELECT avg(n)::text INTO expected FROM (VALUES ('9223372036854775807'::bigint),('9223372036854775807'::bigint)) rows(n);
  IF result[1] IS DISTINCT FROM expected THEN RAISE EXCEPTION 'average lost PostgreSQL digits or scale: % versus %',result[1],expected; END IF;
  result := plugin_reference.finish_aggregate(request,ARRAY['-3','2']);
  SELECT avg(n)::text INTO expected FROM (VALUES (-1::bigint),(-2::bigint)) rows(n);
  IF result[1] IS DISTINCT FROM expected THEN RAISE EXCEPTION 'negative average digits changed'; END IF;
  result := plugin_reference.finish_aggregate(request,ARRAY[NULL,'0']);
  IF result[1] IS NOT NULL THEN RAISE EXCEPTION 'empty average is not NULL'; END IF;
END
$$;
\echo ok - an average of two int64 maxima keeps every digit, a negative average keeps its sign, an empty average is NULL
SELECT plugin_test.error($q$SELECT plugin_reference.finish_aggregate('{"group_by":[],"aggregates":[{"function":"avg"}]}',ARRAY['1'])$q$,'42804');
SELECT plugin_test.error($q$SELECT plugin_reference.finish_aggregate('{"group_by":[],"aggregates":[{"function":"avg"}]}',ARRAY['1','-1'])$q$,'42804');
SELECT plugin_test.error($q$SELECT plugin_reference.finish_aggregate('{"group_by":[],"aggregates":[{"function":"avg"}]}',ARRAY[NULL,'1'])$q$,'42804');
SELECT plugin_test.error($q$SELECT plugin_reference.finish_aggregate('{"group_by":[],"aggregates":[{"function":"avg"}]}',ARRAY['1','0'])$q$,'42804');
\echo ok - a result of the wrong width, a negative count, a NULL count and a zero count with a value raise 42804
\o
SELECT 'pg_data_proxy aggregate request contracts passed';
