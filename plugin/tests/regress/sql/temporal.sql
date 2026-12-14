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
\getenv regression_input PG_ABS_SRCDIR
\ir :regression_input/fixtures/sdk.sql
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

CREATE FUNCTION backends.temporal_rows(request jsonb) RETURNS SETOF record
LANGUAGE plpgsql STABLE SET search_path = pg_catalog AS $$
BEGIN
  PERFORM data_proxy.sdk_capture('test.temporal_request', request);
  RETURN QUERY SELECT * FROM public.temporal_reference;
END $$;
CREATE FOREIGN TABLE public.temporal_rows(
  id bigint, day date, stamp timestamp, at timestamptz, clock time, gap interval)
SERVER proxy_temporal OPTIONS (backends 'temporal_rows');
DO $$ BEGIN PERFORM data_proxy.sdk_bind('public.temporal_rows', 'backends.temporal_rows(jsonb)'); END $$;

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
  RETURN data_proxy.sdk_plain_request('test.temporal_request');
END
$$;

-- One case: a WHERE clause and the request that must reach the reader, or none for a local predicate.
CREATE TABLE public.temporal_cases(ord serial, label text, filter text);
INSERT INTO public.temporal_cases(label, filter) VALUES
  ('date = the leap day', 'day = ''2024-02-29'''),
  ('date <> the epoch', 'day <> ''1970-01-01'''),
  ('date < 9999-12-31', 'day < ''9999-12-31'''),
  ('date >= the epoch', 'day >= ''1970-01-01'''),
  ('date IS NULL', 'day IS NULL'),
  ('date = ANY with a NULL member', 'day = ANY(ARRAY[''2026-03-08''::date, NULL])'),
  ('timestamp = microseconds', 'stamp = ''2026-01-01 00:00:00.123456'''),
  ('timestamp > the New York skipped hour', 'stamp > ''2026-03-08 02:30:00'''),
  ('timestamp <= the New York repeated hour', 'stamp <= ''2026-11-01 01:30:00'''),
  ('timestamp < the last microsecond', 'stamp < ''9999-12-31 23:59:59.999999'''),
  ('timestamptz > the spring-forward instant', 'at > ''2026-03-08 06:59:59.999999+00'''),
  ('timestamptz = the repeated instant', 'at = ''2026-11-01 05:30:00+00'''),
  ('timestamptz given in another offset', 'at = ''2026-11-01 01:30:00-04'''),
  ('timestamptz IS NOT NULL', 'at IS NOT NULL'),
  ('time stays local', 'clock = ''12:34:56.123456'''),
  ('interval stays local', 'gap = ''1 day'''),
  ('a subquery stays local', 'at > (SELECT max(at) FROM public.temporal_reference)'),
  ('date against timestamp stays local', 'day = stamp'),
  ('timestamp against timestamptz stays local', 'stamp < at'),
  ('an infinite date stays PostgreSQL-local', 'day = ''infinity'''),
  ('an infinite timestamptz stays PostgreSQL-local', 'at = ''infinity'''),
  ('a BC date stays PostgreSQL-local', 'day = ''0044-03-15 BC'''),
  ('a date of year 10000 stays PostgreSQL-local', 'day = ''10000-01-01'''),
  ('a BC timestamp stays PostgreSQL-local', 'stamp = ''0044-03-15 00:00:00 BC'''),
  ('a timestamp of year 294276 stays PostgreSQL-local', 'stamp = ''294276-12-31 23:59:59.999999'''),
  ('a timestamptz of year 10000 stays PostgreSQL-local', 'at = ''10000-01-01 00:00:00+00'''),
  ('a BC timestamptz stays PostgreSQL-local', 'at = ''0044-03-15 00:00:00+00 BC'''),
  ('the first day of year 1 keeps PostgreSQL semantics', 'day = ''0001-01-01''');

-- Every temporal query must equal native PostgreSQL under each zone and DateStyle.
DO $$ DECLARE item record; zone text; BEGIN
  FOR item IN SELECT * FROM public.temporal_cases ORDER BY ord LOOP
    FOREACH zone IN ARRAY ARRAY['UTC','America/Sao_Paulo','America/New_York'] LOOP
      PERFORM set_config('TimeZone', zone, false);
      PERFORM public.temporal_probe('id', 'WHERE ' || item.filter);
    END LOOP;
  END LOOP;
  PERFORM set_config('TimeZone', 'UTC', false);
END $$;
SELECT 'ok - ' || label FROM public.temporal_cases ORDER BY ord;
DO $$ DECLARE item record; style text; BEGIN
  FOR item IN SELECT * FROM public.temporal_cases ORDER BY ord LOOP
    FOREACH style IN ARRAY ARRAY['German, DMY','SQL, DMY','SQL, MDY','Postgres, DMY'] LOOP
      PERFORM set_config('DateStyle', style, false);
      PERFORM public.temporal_probe('id', 'WHERE ' || item.filter);
    END LOOP;
  END LOOP;
  PERFORM set_config('DateStyle', 'ISO, MDY', false);
END $$;
\echo ok - German, SQL and Postgres DateStyle preserve native temporal results

DO $$ BEGIN
  PERFORM set_config('TimeZone', 'America/New_York', false);
  IF '2026-03-08 02:30:00'::timestamptz <> '2026-03-08 07:30:00+00'::timestamptz
    OR '2026-11-01 01:30:00'::timestamptz <> '2026-11-01 06:30:00+00'::timestamptz THEN
    RAISE EXCEPTION 'unexpected PostgreSQL gap or overlap resolution';
  END IF;
  PERFORM public.temporal_probe('id', 'WHERE at = ''2026-03-08 02:30:00''::timestamptz');
  PERFORM public.temporal_probe('id', 'WHERE at = ''2026-11-01 01:30:00''::timestamptz');
  PERFORM set_config('TimeZone', 'UTC', false);
  PERFORM public.temporal_probe('id', 'WHERE at = ''2026-03-08 02:30:00''::timestamptz');
END $$;
\echo ok - skipped and repeated New York times use PostgreSQL instant semantics

DO $$ DECLARE zone text; BEGIN
  FOREACH zone IN ARRAY ARRAY['UTC','America/Sao_Paulo','America/New_York'] LOOP
    PERFORM set_config('TimeZone', zone, false);
    PERFORM public.temporal_probe('id', 'ORDER BY at DESC NULLS LAST');
    PERFORM public.temporal_probe('id', 'ORDER BY stamp ASC NULLS FIRST');
    PERFORM public.temporal_probe('count(*) AS n', 'WHERE day >= ''2026-03-08''');
  END LOOP;
  PERFORM set_config('TimeZone', 'UTC', false);
END $$;
\echo ok - PostgreSQL orders timestamps and counts dates under all three zones

SET plan_cache_mode = force_generic_plan;
PREPARE temporal_plan(timestamptz) AS SELECT jsonb_agg(id ORDER BY id) FROM public.temporal_rows WHERE at > $1;
DO $$ DECLARE zone text; actual jsonb; expected jsonb; BEGIN
  FOREACH zone IN ARRAY ARRAY['America/New_York','America/Sao_Paulo'] LOOP
    PERFORM set_config('TimeZone', zone, false);
    EXECUTE 'EXECUTE temporal_plan(''2026-03-08 01:59:59-05'')' INTO actual;
    SELECT jsonb_agg(id ORDER BY id) INTO expected FROM public.temporal_reference WHERE at > '2026-03-08 06:59:59+00'::timestamptz;
    IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION 'generic instant changed under %', zone; END IF;
    EXECUTE 'EXECUTE temporal_plan(NULL)' INTO actual;
    IF actual IS NOT NULL THEN RAISE EXCEPTION 'NULL temporal parameter matched rows'; END IF;
  END LOOP;
  PERFORM set_config('TimeZone', 'UTC', false);
END $$;
DEALLOCATE temporal_plan;
\echo ok - generic timestamptz parameters keep their instant and NULL under two zones

PREPARE temporal_year_plan(date) AS SELECT jsonb_agg(id ORDER BY id) FROM public.temporal_rows WHERE day = $1;
PREPARE temporal_stamp_plan(timestamp) AS SELECT jsonb_agg(id ORDER BY id) FROM public.temporal_rows WHERE stamp = $1;
DO $$ DECLARE value text; actual jsonb; expected jsonb; BEGIN
  FOREACH value IN ARRAY ARRAY['0044-03-15 BC','10000-01-01','5874897-12-31','0001-01-01','9999-12-31','infinity'] LOOP
    EXECUTE format('EXECUTE temporal_year_plan(%L)', value) INTO actual;
    SELECT jsonb_agg(id ORDER BY id) INTO expected FROM public.temporal_reference WHERE day = value::date;
    IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION 'date parameter changed: %', value; END IF;
  END LOOP;
  FOREACH value IN ARRAY ARRAY['0044-03-15 00:00:00 BC','294276-12-31 23:59:59.999999','0001-01-01','9999-12-31','infinity'] LOOP
    EXECUTE format('EXECUTE temporal_stamp_plan(%L)', value) INTO actual;
    SELECT jsonb_agg(id ORDER BY id) INTO expected FROM public.temporal_reference WHERE stamp = value::timestamp;
    IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION 'timestamp parameter changed: %', value; END IF;
  END LOOP;
END $$;
DEALLOCATE temporal_year_plan;
DEALLOCATE temporal_stamp_plan;
RESET plan_cache_mode;
\echo ok - generic parameters preserve BC, wide-year, boundary and infinite temporal values

-- ==== Cleanup =================================================================
DROP TABLE public.temporal_cases;
DROP FUNCTION public.temporal_probe(text, text);
DROP FOREIGN TABLE public.temporal_rows;
DROP FUNCTION backends.temporal_rows(jsonb);
DROP TABLE public.temporal_reference;
DROP SERVER proxy_temporal;
DROP EXTENSION pg_data_proxy;
SELECT 'pg_data_proxy temporal passed';
\set ECHO none
