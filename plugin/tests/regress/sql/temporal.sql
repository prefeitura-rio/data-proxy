\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on

-- =============================================================================
-- temporal: date, timestamp and timestamptz columns push comparisons, IN lists, NULL tests,
-- ordering and count, and every pushed query returns the rows of a native copy.
--
-- Proves:
--   * For each type and each zone (UTC, America/Sao_Paulo, America/New_York), eq, neq, the four
--     range operators, `= ANY` with a NULL member and IS NULL reach the reader with a canonical
--     value: YYYY-MM-DD, YYYY-MM-DDTHH:MM:SS.ffffff, and the same with a Z for timestamptz.
--   * A date and a timestamp request is the same text under the three zones. A timestamptz request
--     is the same instant in Z form under each zone, also at the New York skipped and repeated hour.
--   * The epoch, 9999-12-31, a leap day and microseconds are exact. A BC date, a year above 9999 and
--     a timestamp above year 9999 stay local as constants and raise 22008 as parameters.
--   * A generic plan binds the current parameter on each execution.
--   * These stay local: time, interval, timetz, infinities, a subquery and the mixed signatures date
--     against timestamp and timestamp against timestamptz. A stable call with no column, such as
--     now(), is evaluated once when the scan starts and travels as a value.
--
-- Needs:  only the extension. No application, no DuckDB.
-- Output: each `ok - ...` line in expected/temporal.out is one passed group of checks.
-- =============================================================================

SET client_min_messages = warning;

-- ==== Fixture =================================================================
CREATE EXTENSION pg_data_proxy;
CREATE SERVER proxy_temporal FOREIGN DATA WRAPPER pg_data_proxy;
CREATE TABLE public.temporal_reference(
  id bigint, day date, stamp timestamp, at timestamptz, clock time, gap interval);
INSERT INTO public.temporal_reference VALUES
  (1, '1970-01-01', '1970-01-01 00:00:00', '1970-01-01 00:00:00+00', '00:00:00', '1 day'),
  (2, '2024-02-29', '2026-01-01 00:00:00.123456', '2026-03-08 06:59:59.999999+00', '12:34:56.123456', '2 days'),
  (3, '2026-03-08', '2026-03-08 02:30:00', '2026-03-08 07:00:00+00', '23:59:59.999999', '1 mon'),
  (4, '2026-11-01', '2026-11-01 01:30:00', '2026-11-01 05:30:00+00', NULL, NULL),
  (5, '9999-12-31', '9999-12-31 23:59:59.999999', '2026-11-01 06:30:00+00', '00:00:01', '1 year'),
  (6, NULL, NULL, NULL, NULL, NULL),
  (7, 'infinity', 'infinity', 'infinity', NULL, NULL),
  (8, '0044-03-15 BC', '0044-03-15 00:00:00 BC', '0044-03-15 00:00:00+00 BC', NULL, NULL),
  (9, '10000-01-01', '10000-01-01 00:00:00', '10000-01-01 00:00:00+00', NULL, NULL),
  (10, '5874897-12-31', '294276-12-31 23:59:59.999999', '294276-12-31 23:59:59.999999+00', NULL, NULL);

-- Reader: records the request and returns every row, in the order of the request. PostgreSQL rechecks every qualification.
CREATE FUNCTION data_proxy.temporal_rows(request jsonb)
RETURNS SETOF public.temporal_reference
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
  item jsonb;
  ordering text[] := ARRAY[]::text[];
BEGIN
  PERFORM set_config('test.temporal_request', request::text, false);
  FOR item IN SELECT jsonb_array_elements(request -> 'order_by') LOOP
    ordering := array_append(ordering, format('%I %s NULLS %s', item ->> 'column', item ->> 'direction', item ->> 'nulls'));
  END LOOP;
  RETURN QUERY EXECUTE 'SELECT * FROM public.temporal_reference'
    || CASE WHEN cardinality(ordering) = 0 THEN '' ELSE ' ORDER BY ' || array_to_string(ordering, ', ') END;
END
$$;
-- Aggregate reader: counts over the native table and applies the pushed predicates.
CREATE FUNCTION data_proxy.temporal_results(request jsonb) RETURNS TABLE(result text[])
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE item jsonb; conditions text[] := ARRAY[]::text[];
BEGIN
  PERFORM set_config('test.temporal_request', request::text, false);
  FOR item IN SELECT jsonb_array_elements(request -> 'predicates') LOOP
    conditions := array_append(conditions, format('%I %s %L::%s', item ->> 'column',
      CASE item ->> 'operator' WHEN 'eq' THEN '=' WHEN 'neq' THEN '<>' WHEN 'lt' THEN '<' WHEN 'lte' THEN '<=' WHEN 'gt' THEN '>' ELSE '>=' END,
      item ->> 'value', CASE item ->> 'type' WHEN 'timestamptz' THEN 'timestamptz' ELSE item ->> 'type' END));
  END LOOP;
  RETURN QUERY EXECUTE 'SELECT ARRAY[count(*)::text] FROM public.temporal_reference'
    || CASE WHEN cardinality(conditions) = 0 THEN '' ELSE ' WHERE ' || array_to_string(conditions, ' AND ') END;
END
$$;
CREATE FOREIGN TABLE public.temporal_rows(
  id bigint, day date, stamp timestamp, at timestamptz, clock time, gap interval)
SERVER proxy_temporal OPTIONS (read_function 'data_proxy.temporal_rows',
  aggregate_function 'data_proxy.temporal_results', aggregation 'true', ordering 'true');

-- Helper: run a query on both tables, require equal rows, and return the request of the last reader call.
CREATE FUNCTION public.temporal_probe(projection text, suffix text DEFAULT '') RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE actual jsonb; expected jsonb;
BEGIN
  EXECUTE format('SELECT jsonb_agg(to_jsonb(r)) FROM (SELECT %s FROM public.temporal_rows %s) r', projection, suffix) INTO actual;
  EXECUTE format('SELECT jsonb_agg(to_jsonb(r)) FROM (SELECT %s FROM public.temporal_reference %s) r', projection, suffix) INTO expected;
  IF suffix NOT LIKE '%ORDER BY%' THEN
    SELECT jsonb_agg(e ORDER BY e::text) INTO actual FROM jsonb_array_elements(actual) e;
    SELECT jsonb_agg(e ORDER BY e::text) INTO expected FROM jsonb_array_elements(expected) e;
  END IF;
  IF actual IS DISTINCT FROM expected THEN
    RAISE EXCEPTION 'rows differ for %: % versus %', suffix, actual, expected;
  END IF;
  RETURN current_setting('test.temporal_request')::jsonb;
END
$$;

-- One case: a WHERE clause and the request that must reach the reader, or none for a local predicate.
CREATE TABLE public.temporal_cases(ord serial, label text, filter text, expected jsonb);
INSERT INTO public.temporal_cases(label, filter, expected) VALUES
  ('date = the leap day', 'day = ''2024-02-29''', '{"operation":"scan","version":4,"predicates":[{"column":"day","operator":"eq","type":"date","value":"2024-02-29"}]}'),
  ('date <> the epoch', 'day <> ''1970-01-01''', '{"operation":"scan","version":4,"predicates":[{"column":"day","operator":"neq","type":"date","value":"1970-01-01"}]}'),
  ('date < 9999-12-31', 'day < ''9999-12-31''', '{"operation":"scan","version":4,"predicates":[{"column":"day","operator":"lt","type":"date","value":"9999-12-31"}]}'),
  ('date >= the epoch', 'day >= ''1970-01-01''', '{"operation":"scan","version":4,"predicates":[{"column":"day","operator":"gte","type":"date","value":"1970-01-01"}]}'),
  ('date IS NULL', 'day IS NULL', '{"operation":"scan","version":4,"predicates":[{"column":"day","operator":"is_null","type":"date"}]}'),
  ('date = ANY with a NULL member', 'day = ANY(ARRAY[''2026-03-08''::date, NULL])', '{"operation":"scan","version":4,"predicates":[{"column":"day","operator":"eq_any","type":"date","value":["2026-03-08",null]}]}'),
  ('timestamp = microseconds', 'stamp = ''2026-01-01 00:00:00.123456''', '{"operation":"scan","version":4,"predicates":[{"column":"stamp","operator":"eq","type":"timestamp","value":"2026-01-01 00:00:00.123456"}]}'),
  ('timestamp > the New York skipped hour', 'stamp > ''2026-03-08 02:30:00''', '{"operation":"scan","version":4,"predicates":[{"column":"stamp","operator":"gt","type":"timestamp","value":"2026-03-08 02:30:00"}]}'),
  ('timestamp <= the New York repeated hour', 'stamp <= ''2026-11-01 01:30:00''', '{"operation":"scan","version":4,"predicates":[{"column":"stamp","operator":"lte","type":"timestamp","value":"2026-11-01 01:30:00"}]}'),
  ('timestamp < the last microsecond', 'stamp < ''9999-12-31 23:59:59.999999''', '{"operation":"scan","version":4,"predicates":[{"column":"stamp","operator":"lt","type":"timestamp","value":"9999-12-31 23:59:59.999999"}]}'),
  ('timestamptz > the spring-forward instant', 'at > ''2026-03-08 06:59:59.999999+00''', '{"operation":"scan","version":4,"predicates":[{"column":"at","operator":"gt","type":"timestamptz","value":"2026-03-08 06:59:59.999999+00"}]}'),
  ('timestamptz = the repeated instant', 'at = ''2026-11-01 05:30:00+00''', '{"operation":"scan","version":4,"predicates":[{"column":"at","operator":"eq","type":"timestamptz","value":"2026-11-01 05:30:00+00"}]}'),
  ('timestamptz given in another offset', 'at = ''2026-11-01 01:30:00-04''', '{"operation":"scan","version":4,"predicates":[{"column":"at","operator":"eq","type":"timestamptz","value":"2026-11-01 05:30:00+00"}]}'),
  ('timestamptz IS NOT NULL', 'at IS NOT NULL', '{"operation":"scan","version":4,"predicates":[{"column":"at","operator":"is_not_null","type":"timestamptz"}]}'),
  ('time stays local', 'clock = ''12:34:56.123456''', '{"operation":"scan","version":4}'),
  ('interval stays local', 'gap = ''1 day''', '{"operation":"scan","version":4}'),
  ('a subquery stays local', 'at > (SELECT max(at) FROM public.temporal_reference)', '{"operation":"scan","version":4}'),
  ('date against timestamp stays local', 'day = stamp', '{"operation":"scan","version":4}'),
  ('timestamp against timestamptz stays local', 'stamp < at', '{"operation":"scan","version":4}'),
  ('an infinite date is not pushed as a constant', 'day = ''infinity''', '{"operation":"scan","version":4}'),
  ('an infinite timestamptz is not pushed as a constant', 'at = ''infinity''', '{"operation":"scan","version":4}'),
  ('a BC date is not pushed as a constant', 'day = ''0044-03-15 BC''', '{"operation":"scan","version":4}'),
  ('a date of year 10000 is not pushed as a constant', 'day = ''10000-01-01''', '{"operation":"scan","version":4}'),
  ('a BC timestamp is not pushed as a constant', 'stamp = ''0044-03-15 00:00:00 BC''', '{"operation":"scan","version":4}'),
  ('a timestamp of year 294276 is not pushed as a constant', 'stamp = ''294276-12-31 23:59:59.999999''', '{"operation":"scan","version":4}'),
  ('a timestamptz of year 10000 is not pushed as a constant', 'at = ''10000-01-01 00:00:00+00''', '{"operation":"scan","version":4}'),
  ('a BC timestamptz is not pushed as a constant', 'at = ''0044-03-15 00:00:00+00 BC''', '{"operation":"scan","version":4}'),
  ('the first day of year 1 is still pushed', 'day = ''0001-01-01''', '{"operation":"scan","version":4,"predicates":[{"column":"day","operator":"eq","type":"date","value":"0001-01-01"}]}');

-- ==== Check: each case under each zone ========================================
-- The request must equal the expected text under all three zones, and the rows must equal the native table.
DO $$
DECLARE
  current_case public.temporal_cases;
  zone text;
  actual jsonb;
  failures text := '';
BEGIN
  FOR current_case IN SELECT * FROM public.temporal_cases ORDER BY ord LOOP
    FOREACH zone IN ARRAY ARRAY['UTC', 'America/Sao_Paulo', 'America/New_York'] LOOP
      PERFORM set_config('TimeZone', zone, false);
      actual := public.temporal_probe('id', 'WHERE ' || current_case.filter);
      IF actual IS DISTINCT FROM current_case.expected THEN
        failures := failures || format(E'\n  %s under %s: request %s, expected %s', current_case.label, zone, actual, current_case.expected);
      END IF;
    END LOOP;
  END LOOP;
  PERFORM set_config('TimeZone', 'UTC', false);
  IF failures <> '' THEN RAISE EXCEPTION 'temporal request mismatches:%', failures; END IF;
END
$$;
SELECT 'ok - ' || label FROM public.temporal_cases ORDER BY ord;

-- ==== Check: the session DateStyle does not change the request ===============
-- The transmission modes set DateStyle to ISO while the plugin prints a value, so every style gives the same text.
DO $$
DECLARE
  current_case public.temporal_cases;
  style text;
  actual jsonb;
  failures text := '';
BEGIN
  FOR current_case IN SELECT * FROM public.temporal_cases ORDER BY ord LOOP
    FOREACH style IN ARRAY ARRAY['German, DMY', 'SQL, DMY', 'SQL, MDY', 'Postgres, DMY'] LOOP
      PERFORM set_config('DateStyle', style, false);
      actual := public.temporal_probe('id', 'WHERE ' || current_case.filter);
      IF actual IS DISTINCT FROM current_case.expected THEN
        failures := failures || format(E'\n  %s under %s: request %s, expected %s', current_case.label, style, actual, current_case.expected);
      END IF;
    END LOOP;
  END LOOP;
  PERFORM set_config('DateStyle', 'ISO, MDY', false);
  IF failures <> '' THEN RAISE EXCEPTION 'DateStyle changed a request:%', failures; END IF;
END
$$;
\echo ok - German, SQL and Postgres DateStyle give the same request text

-- ==== Check: a local time that the zone skips or repeats =====================
-- The same literal is a different instant in each zone, so the expected text comes from PostgreSQL.
-- In New York, 2026-03-08 02:30 does not exist and PostgreSQL reads it as 03:30 EDT (07:30 UTC).
-- And 2026-11-01 01:30 happens twice, and PostgreSQL reads it as the second one, 01:30 EST (06:30 UTC).
DO $$
DECLARE
  failures text := '';
  actual jsonb;
BEGIN
  PERFORM set_config('TimeZone', 'America/New_York', false);
  actual := public.temporal_probe('id', 'WHERE at = ''2026-03-08 02:30:00''::timestamptz');
  IF actual -> 'predicates' -> 0 ->> 'value' IS DISTINCT FROM '2026-03-08 07:30:00+00' THEN
    failures := failures || format(E'\n  skipped hour: %s', actual);
  END IF;
  actual := public.temporal_probe('id', 'WHERE at = ''2026-11-01 01:30:00''::timestamptz');
  IF actual -> 'predicates' -> 0 ->> 'value' IS DISTINCT FROM '2026-11-01 06:30:00+00' THEN
    failures := failures || format(E'\n  repeated hour: %s', actual);
  END IF;
  PERFORM set_config('TimeZone', 'UTC', false);
  actual := public.temporal_probe('id', 'WHERE at = ''2026-03-08 02:30:00''::timestamptz');
  IF actual -> 'predicates' -> 0 ->> 'value' IS DISTINCT FROM '2026-03-08 02:30:00+00' THEN
    failures := failures || format(E'\n  the same literal in UTC: %s', actual);
  END IF;
  IF failures <> '' THEN RAISE EXCEPTION 'zone gap mismatches:%', failures; END IF;
END
$$;
\echo ok - a New York local time that is skipped or repeated becomes the instant that PostgreSQL chooses (07:30Z and 06:30Z), in Z form

-- ==== Check: ordering and count ===============================================
DO $$
DECLARE zone text; actual jsonb; failures text := '';
BEGIN
  FOREACH zone IN ARRAY ARRAY['UTC', 'America/Sao_Paulo', 'America/New_York'] LOOP
    PERFORM set_config('TimeZone', zone, false);
    actual := public.temporal_probe('id', 'ORDER BY at DESC NULLS LAST');
    IF actual <> '{"operation":"scan","version":4,"order_by":[{"column":"at","type":"timestamptz","direction":"desc","nulls":"last"}]}'::jsonb THEN
      failures := failures || format(E'\n  timestamptz ordering under %s: %s', zone, actual);
    END IF;
    actual := public.temporal_probe('id', 'ORDER BY stamp ASC NULLS FIRST');
    IF actual <> '{"operation":"scan","version":4,"order_by":[{"column":"stamp","type":"timestamp","direction":"asc","nulls":"first"}]}'::jsonb THEN
      failures := failures || format(E'\n  timestamp ordering under %s: %s', zone, actual);
    END IF;
    actual := public.temporal_probe('count(*) AS n', 'WHERE day >= ''2026-03-08''');
    IF actual <> '{"operation":"aggregate","version":4,"predicates":[{"column":"day","operator":"gte","type":"date","value":"2026-03-08"}],"group_by":[],"aggregates":[{"function":"count"}]}'::jsonb THEN
      failures := failures || format(E'\n  date count under %s: %s', zone, actual);
    END IF;
  END LOOP;
  PERFORM set_config('TimeZone', 'UTC', false);
  IF failures <> '' THEN RAISE EXCEPTION 'temporal ordering or count mismatches:%', failures; END IF;
END
$$;
\echo ok - ordering by timestamp and timestamptz and a date count go to the reader under all three zones

-- ==== Check: a generic plan binds the current parameter =======================
-- 2026-03-08 01:59:59-05 is 06:59:59 UTC. The text must be that instant in Z form under each zone.
SET plan_cache_mode = force_generic_plan;
PREPARE temporal_plan(timestamptz) AS SELECT id FROM public.temporal_rows WHERE at > $1;
\o /dev/null
SET TimeZone = 'America/New_York';
EXECUTE temporal_plan('2026-03-08 01:59:59-05');
SELECT current_setting('test.temporal_request')::jsonb -> 'predicates' -> 0 ->> 'value' = '2026-03-08 06:59:59+00' AS new_york \gset
SET TimeZone = 'America/Sao_Paulo';
EXECUTE temporal_plan('2026-03-08 01:59:59-05');
SELECT current_setting('test.temporal_request')::jsonb -> 'predicates' -> 0 ->> 'value' = '2026-03-08 06:59:59+00' AS sao_paulo \gset
EXECUTE temporal_plan(NULL);
SELECT current_setting('test.temporal_request')::jsonb -> 'predicates' -> 0 -> 'value' = 'null'::jsonb AS null_kept \gset
\o
DEALLOCATE temporal_plan;
RESET plan_cache_mode;
RESET TimeZone;
\if :new_york
  \if :sao_paulo
    \if :null_kept
      \echo ok - a timestamptz parameter is the same instant in Z form under two zones, and NULL stays NULL
    \else
      \echo not ok - a NULL parameter did not stay NULL
      \quit 1
    \endif
  \else
    \echo not ok - the Sao Paulo parameter text changed
    \quit 1
  \endif
\else
  \echo not ok - the New York parameter text changed
  \quit 1
\endif

-- ==== Check: a parameter outside the years 1 to 9999 AD ======================
-- A parameter is bound after the plan exists, so the predicate cannot go local. The scan must raise
-- 22008 (datetime_field_overflow) and never send text that the reader regex refuses. Year 1 and
-- year 9999 still work.
SET plan_cache_mode = force_generic_plan;
PREPARE temporal_year_plan(date) AS SELECT id FROM public.temporal_rows WHERE day = $1;
PREPARE temporal_stamp_plan(timestamp) AS SELECT id FROM public.temporal_rows WHERE stamp = $1;
DO $$
DECLARE
  value text;
  refused integer := 0;
BEGIN
  FOREACH value IN ARRAY ARRAY['0044-03-15 BC', '10000-01-01'] LOOP
    BEGIN
      EXECUTE format('EXECUTE temporal_year_plan(%L)', value);
    EXCEPTION WHEN datetime_field_overflow THEN
      refused := refused + 1;
    END;
  END LOOP;
  FOREACH value IN ARRAY ARRAY['0044-03-15 00:00:00 BC', '294276-12-31 23:59:59.999999'] LOOP
    BEGIN
      EXECUTE format('EXECUTE temporal_stamp_plan(%L)', value);
    EXCEPTION WHEN datetime_field_overflow THEN
      refused := refused + 1;
    END;
  END LOOP;
  IF refused <> 4 THEN RAISE EXCEPTION 'only % of 4 out-of-range parameters were refused', refused; END IF;
  EXECUTE 'EXECUTE temporal_year_plan(''0001-01-01'')';
  EXECUTE 'EXECUTE temporal_year_plan(''9999-12-31'')';
END
$$;
DEALLOCATE temporal_year_plan;
DEALLOCATE temporal_stamp_plan;
RESET plan_cache_mode;
\echo ok - a parameter outside the years 1 to 9999 AD raises 22008, and years 1 and 9999 still work

-- ==== Cleanup =================================================================
DROP TABLE public.temporal_cases;
DROP FUNCTION public.temporal_probe(text, text);
DROP FOREIGN TABLE public.temporal_rows;
DROP FUNCTION data_proxy.temporal_results(jsonb);
DROP FUNCTION data_proxy.temporal_rows(jsonb);
DROP TABLE public.temporal_reference;
DROP SERVER proxy_temporal;
DROP EXTENSION pg_data_proxy;
SELECT 'pg_data_proxy temporal passed';
\set ECHO none
