\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on

-- =============================================================================
-- intervals: the C renderer of an interval grant keeps the rows that the old interval_predicate keeps.
--
-- Proves:
--   * For each grant, DuckDB keeps the same rows with backends.duckdb__interval_filter and with
--     plugin_reference.interval_predicate. The text of a timestamp may differ. The rows are the contract.
--   * Those rows are the expected rows: the four bound flags, a decimal that
--     must not round, integers above 2^53, a date, an open timestamp and a timestamptz with an offset.
--   * A grant that the column cannot hold fails with 22023: a text column, a date interval on a number
--     column, a bound that needs more than 38 digits, an interval type that does not exist.
--
-- Needs:  the application fixture (the old routing functions and DuckDB). No row of the application is read.
-- Output: each `ok - ...` line in expected/intervals.out is one passed group of checks.
-- =============================================================================

\o /dev/null
SET client_min_messages = warning;

-- ==== Fixture =================================================================
-- Run a condition in DuckDB over the given values, and return the ids that it keeps.
-- The column is named "Mixed Case", so a condition that does not quote the name fails.
CREATE FUNCTION plugin_test.range_ids(p_type text, p_values text[], p_condition text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE result text;
BEGIN
  EXECUTE format($q$SELECT coalesce(string_agg(r['id']::text, ',' ORDER BY r['id']::bigint), '') FROM duckdb.query(%L) r$q$,
    format('SELECT id FROM (SELECT * FROM (VALUES %s) AS t(id, "Mixed Case")) AS t(id, "Mixed Case") WHERE %s',
      (SELECT string_agg(format('(%s, CAST(%L AS %s))', n - 1, v, p_type), ', ' ORDER BY n)
         FROM unnest(p_values) WITH ORDINALITY AS u(v, n)),
      p_condition)) INTO result;
  RETURN result;
END $$;

-- Check one grant: DuckDB keeps the expected ids with the C condition, and the same ids with the old one.
-- The text may differ, because PostgreSQL prints a timestamp in its own ISO form and the old code used to_char.
CREATE FUNCTION plugin_test.range_case(p_label text, p_interval jsonb, p_type text, p_values text[], p_expected text)
RETURNS void LANGUAGE plpgsql AS $$
DECLARE kept text; old text;
BEGIN
  kept := plugin_test.range_ids(p_type, p_values, backends.duckdb__interval_filter(p_interval, p_type, 'Mixed Case'));
  old := plugin_test.range_ids(p_type, p_values, plugin_reference.interval_predicate(p_interval, p_type, 'Mixed Case'));
  IF old IS DISTINCT FROM p_expected THEN
    RAISE EXCEPTION 'interval %: the old condition keeps % and not %', p_label, old, p_expected;
  END IF;
  IF kept IS DISTINCT FROM p_expected THEN
    RAISE EXCEPTION 'interval % keeps % and not %', p_label, kept, p_expected;
  END IF;
END $$;

-- Check that a grant is refused with 22023.
CREATE FUNCTION plugin_test.range_refused(p_label text, p_interval jsonb, p_type text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  BEGIN
    PERFORM backends.duckdb__interval_filter(p_interval, p_type, 'Mixed Case');
  EXCEPTION WHEN invalid_parameter_value THEN
    RETURN;
  END;
  RAISE EXCEPTION 'interval % was not refused', p_label;
END $$;

-- ==== Check: the four bound flags of a number ===================================
SELECT plugin_test.range_case('number ' || b, jsonb_build_object('type', 'number', 'lower', '1', 'upper', '10', 'bounds', b),
  'BIGINT', ARRAY['0', '1', '2', '10', '11'], e)
FROM (VALUES ('[]', '1,2,3'), ('[)', '1,2'), ('(]', '2,3'), ('()', '2')) AS c(b, e);
\echo ok - the four bound flags of a number keep the expected rows and match the old one

-- ==== Check: exact numbers ======================================================
SELECT plugin_test.range_case('decimal does not round',
  '{"type":"number","lower":"1.005","upper":"1.015","bounds":"[]"}', 'DECIMAL(10,2)',
  ARRAY['1.00', '1.01', '1.02'], '1');
SELECT plugin_test.range_case('integers above 2^53',
  '{"type":"number","lower":"9007199254740993","upper":"9007199254740994","bounds":"[]"}', 'BIGINT',
  ARRAY['9007199254740992', '9007199254740993', '9007199254740994'], '1,2');
SELECT plugin_test.range_case('trailing zeros of a bound',
  '{"type":"number","lower":"1.500","bounds":"[)"}', 'DECIMAL(10,1)', ARRAY['1.4', '1.5', '1.6'], '1,2');
SELECT plugin_test.range_case('one open end',
  '{"type":"number","upper":"5","bounds":"(]"}', 'INTEGER', ARRAY['4', '5', '6'], '0,1');
SELECT plugin_test.range_case('a float column',
  '{"type":"number","lower":"1","upper":"2","bounds":"[]"}', 'DOUBLE', ARRAY['0.5', '1.5', '2.5'], '1');
SELECT plugin_test.range_case('a negative bound',
  '{"type":"number","lower":"-2.5","upper":"-1","bounds":"[]"}', 'DECIMAL(5,1)', ARRAY['-3.0', '-2.5', '-1.0', '0.0'], '1,2');
SELECT plugin_test.range_case('38 digits in the column and the bound',
  '{"type":"number","lower":"99999999999999999999999999999999999999","bounds":"[]"}', 'DECIMAL(38,0)',
  ARRAY['99999999999999999999999999999999999998', '99999999999999999999999999999999999999'], '1');
-- The column scale alone decides the cast: both bounds are whole numbers, and the column holds cents.
SELECT plugin_test.range_case('column scale with whole bounds',
  '{"type":"number","lower":"1","upper":"2","bounds":"[]"}', 'DECIMAL(10,2)', ARRAY['0.99', '1.00', '2.00', '2.01'], '1,2');
-- Trailing zeros of a bound do not count: 5.0 followed by 36 zeros is 5, so it fits a BIGINT.
SELECT plugin_test.range_case('a bound with 36 trailing zeros against BIGINT',
  '{"type":"number","lower":"5.000000000000000000000000000000000000","bounds":"[]"}', 'BIGINT', ARRAY['4', '5', '6'], '1,2');
-- A float column has no 38 digit limit: a huge bound still compares.
SELECT plugin_test.range_case('a float column with a bound of 40 digits',
  '{"type":"number","lower":"1000000000000000000000000000000000000000","bounds":"[]"}', 'DOUBLE',
  ARRAY['1.0', '2000000000000000000000000000000000000000'], '1');
-- The digits of a DECIMAL(p,s) are p - s. DECIMAL(38,2) holds 36 integer digits, so a bound of 37 digits is refused.
SELECT plugin_test.range_case('DECIMAL(38,2) with a 36 digit bound',
  '{"type":"number","lower":"100000000000000000000000000000000000","bounds":"[]"}', 'DECIMAL(38,2)',
  ARRAY['99999999999999999999999999999999999.99', '100000000000000000000000000000000000.00'], '1');
\echo ok - decimals do not round, integers above 2^53 stay exact, and zeros, signs and floats work

-- ==== Check: dates and timestamps ===============================================
SELECT plugin_test.range_case('date',
  '{"type":"date","lower":"2026-01-01","upper":"2026-02-01","bounds":"[)"}', 'DATE',
  ARRAY['2025-12-31', '2026-01-01', '2026-02-01'], '1');
SELECT plugin_test.range_case('infinite dates stay out of an interval with an open end',
  '{"type":"date","lower":"2025-01-01","bounds":"[]"}', 'DATE', ARRAY['2026-01-01', 'infinity', '-infinity'], '0');
SELECT plugin_test.range_case('infinite dates stay out of an interval with an open start',
  '{"type":"date","upper":"2025-01-01","bounds":"[]"}', 'DATE', ARRAY['2024-01-01', 'infinity', '-infinity'], '0');
SELECT plugin_test.range_case('infinite floats stay out of an interval with an open end',
  '{"type":"number","lower":"1","bounds":"[]"}', 'DOUBLE', ARRAY['1.5', 'inf', '-inf'], '0');
SELECT plugin_test.range_case('open timestamp',
  '{"type":"timestamp","upper":"2026-01-01T00:00:00","bounds":"(]"}', 'TIMESTAMP',
  ARRAY['2025-12-31T23:59:59', '2026-01-01T00:00:00', '2026-01-01T00:00:01'], '0,1');
SELECT plugin_test.range_case('timestamptz with an offset',
  '{"type":"timestamptz","lower":"2026-01-01T00:00:00Z","bounds":"()"}', 'TIMESTAMPTZ',
  ARRAY['2025-12-31T21:00:00-03:00', '2026-01-01T01:00:00Z'], '1');
SELECT plugin_test.range_case('timestamp with microseconds',
  '{"type":"timestamp","lower":"2026-01-01T00:00:00.000001","bounds":"[]"}', 'TIMESTAMP',
  ARRAY['2026-01-01T00:00:00', '2026-01-01T00:00:00.000001'], '1');
SELECT plugin_test.range_case('a timestamp column of seconds',
  '{"type":"timestamp","lower":"2026-01-01T00:00:00","bounds":"[]"}', 'TIMESTAMP_S',
  ARRAY['2025-12-31T23:59:59', '2026-01-01T00:00:00'], '1');
\echo ok - a date, an open timestamp, a timestamptz, microseconds and infinite values keep the expected rows and match the old one

-- ==== Check: the session does not change the text ===============================
SET DateStyle = 'German, DMY';
SET TimeZone = 'Asia/Tokyo';
SELECT plugin_test.range_case('date under German DateStyle',
  '{"type":"date","lower":"2026-01-01","bounds":"[]"}', 'DATE', ARRAY['2025-12-31', '2026-01-01'], '1');
SELECT plugin_test.range_case('timestamptz under another zone',
  '{"type":"timestamptz","lower":"2026-01-01T00:00:00Z","bounds":"[]"}', 'TIMESTAMPTZ',
  ARRAY['2025-12-31T23:59:59Z', '2026-01-01T00:00:00Z'], '1');
RESET DateStyle;
RESET TimeZone;
\echo ok - DateStyle and TimeZone of the session do not change the condition

-- ==== Check: a grant that the column cannot hold ================================
SELECT plugin_test.range_refused('text column', '{"type":"number","lower":"1","bounds":"[]"}', 'VARCHAR');
SELECT plugin_test.range_refused('date interval on a number column', '{"type":"date","lower":"2026-01-01","bounds":"[]"}', 'BIGINT');
SELECT plugin_test.range_refused('number interval on a date column', '{"type":"number","lower":"1","bounds":"[]"}', 'DATE');
SELECT plugin_test.range_refused('timestamp interval on a timestamptz column',
  '{"type":"timestamp","lower":"2026-01-01T00:00:00","bounds":"[]"}', 'TIMESTAMPTZ');
SELECT plugin_test.range_refused('timestamptz interval on a timestamp column',
  '{"type":"timestamptz","lower":"2026-01-01T00:00:00Z","bounds":"[]"}', 'TIMESTAMP');
SELECT plugin_test.range_refused('an unknown interval type', '{"type":"uuid","lower":"a","bounds":"[]"}', 'UUID');
SELECT plugin_test.range_refused('a bound and a column that need more than 38 digits',
  '{"type":"number","lower":"0.00000000000000000000000000000000000001","bounds":"[]"}', 'DECIMAL(20,0)');
SELECT plugin_test.range_refused('a column of 38 digits with a fraction bound',
  '{"type":"number","lower":"0.5","bounds":"[]"}', 'DECIMAL(38,0)');
SELECT plugin_test.range_refused('a bound of 37 digits against DECIMAL(38,2)',
  '{"type":"number","lower":"1000000000000000000000000000000000000","bounds":"[]"}', 'DECIMAL(38,2)');
SELECT plugin_test.range_refused('a bound of 3 decimals against DECIMAL(38,2) needs 39 digits',
  '{"type":"number","lower":"1.001","bounds":"[]"}', 'DECIMAL(38,2)');
SELECT plugin_test.range_refused('a bound that is not a number', '{"type":"number","lower":"NaN","bounds":"[]"}', 'BIGINT');
SELECT plugin_test.range_refused('an interval with no bound', '{"type":"number","bounds":"[]"}', 'BIGINT');
SELECT plugin_test.range_refused('a bounds flag of one character', '{"type":"number","lower":"1","bounds":"["}', 'BIGINT');
SELECT plugin_test.range_refused('a bounds flag of three characters', '{"type":"number","lower":"1","bounds":"[]]"}', 'BIGINT');
SELECT plugin_test.range_refused('an interval with no bounds flags', '{"type":"number","lower":"1"}', 'BIGINT');
\echo ok - a column that cannot hold the grant, a bound that is not finite and a grant without a bound fail with 22023

-- ==== Check: the function is private ============================================
-- The migration owner is a superuser, so has_function_privilege would say yes. Read the ACL, as the install test does.
DO $$
DECLARE entry regprocedure := 'backends.duckdb__interval_filter(jsonb, text, text)'::regprocedure;
DECLARE extra text;
BEGIN
  SELECT string_agg(a.grantee::regrole::text || ':' || a.privilege_type, ',') INTO extra
  FROM pg_proc p CROSS JOIN LATERAL aclexplode(coalesce(p.proacl, acldefault('f', p.proowner))) a
  WHERE p.oid = entry AND a.grantee <> p.proowner;
  IF extra IS NOT NULL OR has_function_privilege('dp_api', entry, 'EXECUTE') OR has_function_privilege('anon', entry, 'EXECUTE') THEN
    RAISE EXCEPTION 'the renderer is open: %', extra;
  END IF;
END
$$;
\echo ok - PUBLIC and the request roles have no EXECUTE on the renderer

-- ==== Cleanup =================================================================
DROP FUNCTION plugin_test.range_refused(text, jsonb, text);
DROP FUNCTION plugin_test.range_case(text, jsonb, text, text[], text);
DROP FUNCTION plugin_test.range_ids(text, text[], text);
\o
SELECT 'pg_data_proxy interval renderer passed';
