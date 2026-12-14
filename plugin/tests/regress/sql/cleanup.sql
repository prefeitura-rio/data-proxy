\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on

-- =============================================================================
-- cleanup: a failed, cancelled or abandoned scan frees its rows and leaks no memory.
--
-- Proves:
--   * A reader that fails after 3000 spilled rows (P0001) leaves the backend usable.
--   * A value that cannot convert (invalid jsonb, 22P02) fails after rows were stored.
--   * A timeout (57014) with a loaded result set cancels the scan and frees the rows.
--   * A nested loop rescans a spilled result and returns every row each time.
--   * A LIMIT stops early and the next scan is complete.
--   * Backend memory stays flat across 60 repeated failures and 60 successes.
--
-- Needs:  only the extension. No application, no DuckDB.
-- Output: each `ok - ...` line in expected/cleanup.out is one passed check.
--         `expect SQLSTATE 57014` marks the error that the test provokes on purpose.
-- =============================================================================

SET client_min_messages = warning;

-- ==== Fixture =================================================================
CREATE EXTENSION pg_data_proxy;
\getenv regression_input PG_ABS_SRCDIR
\ir :regression_input/fixtures/sdk.sql
CREATE SERVER pg_data_proxy_test FOREIGN DATA WRAPPER pg_data_proxy;

-- Readers: one that works, and three that fail after producing rows.
CREATE FUNCTION backends.clean_ok(jsonb) RETURNS SETOF record
LANGUAGE sql STABLE SET search_path = pg_catalog AS $$
  SELECT n::bigint, repeat('x', 1024) FROM generate_series(1, 5000) AS n
$$;
-- The 3,001st row raises an error after the tuplestore holds spilled rows.
CREATE FUNCTION backends.clean_error(jsonb) RETURNS SETOF record
LANGUAGE plpgsql STABLE SET search_path = pg_catalog AS $$
BEGIN
  RETURN QUERY SELECT n::bigint, repeat('x', 1024) FROM generate_series(1, 3000) AS n;
  RAISE EXCEPTION 'reader failed after rows' USING ERRCODE = 'P0001';
END $$;
-- The reader returns text for a jsonb column, and the last value is not valid JSON.
-- The descriptor allows this pair, so the failure comes from the jsonb input function after stored rows.
CREATE FUNCTION backends.clean_bad_value(jsonb) RETURNS SETOF record
LANGUAGE sql STABLE SET search_path = pg_catalog AS $$
  SELECT n::bigint, (CASE WHEN n = 3000 THEN '{broken' ELSE '{"k":' || n || ',"pad":"' || repeat('x', 1000) || '"}' END)::jsonb
  FROM generate_series(1, 3000) AS n
$$;
-- The reader sleeps after producing its rows, so a timeout fires with a loaded result set.
CREATE FUNCTION backends.clean_slow(jsonb) RETURNS SETOF record
LANGUAGE plpgsql STABLE SET search_path = pg_catalog AS $$
BEGIN
  RETURN QUERY SELECT n::bigint, repeat('x', 1024) FROM generate_series(1, 3000) AS n;
  PERFORM pg_sleep(10);
END $$;


-- Helper: raise when a check fails, otherwise print `ok - <label>`.
CREATE FUNCTION public.test_ok(label text, passed boolean) RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
  IF passed IS NOT TRUE THEN RAISE EXCEPTION 'check failed: %', label; END IF;
  RETURN 'ok - ' || label;
END
$$;

CREATE FOREIGN TABLE public.clean_ok(id bigint, payload text) SERVER pg_data_proxy_test OPTIONS (backends 'clean_ok');
DO $$ BEGIN PERFORM data_proxy.sdk_bind('public.clean_ok', 'backends.clean_ok(jsonb)'); END $$;
CREATE FOREIGN TABLE public.clean_error(id bigint, payload text) SERVER pg_data_proxy_test OPTIONS (backends 'clean_error');
DO $$ BEGIN PERFORM data_proxy.sdk_bind('public.clean_error', 'backends.clean_error(jsonb)'); END $$;
CREATE FOREIGN TABLE public.clean_bad_value(id bigint, payload jsonb) SERVER pg_data_proxy_test OPTIONS (backends 'clean_bad_value');
DO $$ BEGIN PERFORM data_proxy.sdk_bind('public.clean_bad_value', 'backends.clean_bad_value(jsonb)'); END $$;
CREATE FOREIGN TABLE public.clean_slow(id bigint, payload text) SERVER pg_data_proxy_test OPTIONS (backends 'clean_slow');
DO $$ BEGIN PERFORM data_proxy.sdk_bind('public.clean_slow', 'backends.clean_slow(jsonb)'); END $$;

-- Count the backend's allocated memory, so a leak anywhere shows as growth.
CREATE FUNCTION data_proxy.clean_bytes() RETURNS bigint LANGUAGE sql AS
  'SELECT sum(total_bytes)::bigint FROM pg_backend_memory_contexts';

-- Helper: require a SQLSTATE from a command, then print `ok - <label>`.
CREATE FUNCTION data_proxy.clean_expect(label text, command text, expected_state text) RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
  BEGIN
    EXECUTE command;
  EXCEPTION WHEN OTHERS THEN
    IF SQLSTATE = expected_state THEN RETURN 'ok - ' || label; END IF;
    RAISE EXCEPTION 'unexpected % (%) for %', SQLSTATE, SQLERRM, command;
  END;
  RAISE EXCEPTION 'command did not fail: %', command;
END $$;


-- ==== Check: failures leave the backend usable ================================
SET work_mem = '64kB';

-- A reader that fails after spilled rows leaves the backend usable and the next scan complete.
SELECT data_proxy.clean_expect('a reader that fails after 3000 spilled rows raises P0001',
  'SELECT count(*) FROM public.clean_error', 'P0001');
SELECT public.test_ok('a full scan works after a reader error', count(*) = 5000 AND sum(id) = 12502500) FROM public.clean_ok;

-- A value that cannot convert fails after rows were stored, with the input function's SQLSTATE.
SELECT data_proxy.clean_expect('a value that is not valid jsonb raises 22P02 after rows were stored',
  'SELECT count(*) FROM public.clean_bad_value', '22P02');
SELECT public.test_ok('a full scan works after a bad value', count(*) = 5000) FROM public.clean_ok;

-- A timeout after the rows exist cancels the scan and frees them.
SET statement_timeout = '300ms';
\set VERBOSITY sqlstate
\set ON_ERROR_STOP off
\echo expect SQLSTATE 57014 (query_canceled) from the slow reader:
SELECT count(*) FROM public.clean_slow;
\set ON_ERROR_STOP on
\set VERBOSITY default
RESET statement_timeout;
SELECT public.test_ok('a full scan works after a timeout', count(*) = 5000) FROM public.clean_ok;


-- ==== Check: rescan and early stop ============================================
-- A nested loop rescans a spilled scan, and every rescan returns the complete rows.
SET enable_hashjoin = off;
SET enable_mergejoin = off;
SET enable_material = off;
SELECT public.test_ok('3 rescans of a spilled scan return 15000 complete rows',
  count(*) = 15000 AND sum(f.id) = 3 * 12502500 AND sum(length(f.payload)) = 3 * 5120000)
FROM generate_series(1, 3) AS outer_rows
CROSS JOIN LATERAL (SELECT id, payload FROM public.clean_ok OFFSET outer_rows * 0) AS f;
RESET enable_hashjoin;
RESET enable_mergejoin;
RESET enable_material;

-- A limit stops the read early. The scan is still complete in the next statement and holds nothing.
SELECT public.test_ok('LIMIT 10 returns 10 rows', count(*) = 10) FROM (SELECT * FROM public.clean_ok LIMIT 10) l;
SELECT public.test_ok('a full scan works after a LIMIT', count(*) = 5000) FROM public.clean_ok;


-- ==== Check: memory stays flat ================================================
-- Repeat each failure, and require flat memory. A leak per failure grows with the count of repetitions.
CREATE TABLE data_proxy.clean_growth(label text, early bigint, late bigint);
DO $$
DECLARE
  failure text;
  command text;
  expected text;
  early bigint;
  late bigint;
BEGIN
  FOR failure, command, expected IN VALUES
    ('reader error', 'SELECT count(*) FROM public.clean_error', 'P0001'),
    ('bad value', 'SELECT count(*) FROM public.clean_bad_value', '22P02'),
    ('success', 'SELECT count(*) FROM public.clean_ok', 'ok')
  LOOP
    FOR i IN 1..60 LOOP
      BEGIN
        EXECUTE command;
      EXCEPTION WHEN OTHERS THEN
        IF SQLSTATE <> expected THEN RAISE; END IF;
      END;
      IF i = 10 THEN early := data_proxy.clean_bytes(); END IF;
    END LOOP;
    late := data_proxy.clean_bytes();
    INSERT INTO data_proxy.clean_growth VALUES (failure, early, late);
  END LOOP;
END $$;
-- Allow a small fixed drift for catalog and plan caches. A leaked result set costs megabytes per failure.
DO $$
BEGIN
  IF EXISTS (SELECT FROM data_proxy.clean_growth WHERE late - early >= 262144) THEN
    RAISE EXCEPTION 'backend memory grew across repeated scans: %', (SELECT jsonb_agg(to_jsonb(g)) FROM data_proxy.clean_growth g);
  END IF;
END $$;
\echo ok - backend memory grows less than 256 kB over 60 reader errors, 60 bad values and 60 successes
RESET work_mem;

-- ==== Cleanup =================================================================


DROP TABLE data_proxy.clean_growth;
DROP FOREIGN TABLE public.clean_ok, public.clean_error, public.clean_bad_value, public.clean_slow;
DROP FUNCTION backends.clean_ok(jsonb), backends.clean_error(jsonb), backends.clean_bad_value(jsonb), backends.clean_slow(jsonb),
  data_proxy.clean_bytes(), data_proxy.clean_expect(text, text, text);
DROP FUNCTION public.test_ok(text, boolean);
DROP SERVER pg_data_proxy_test;
DROP EXTENSION pg_data_proxy;
SELECT 'pg_data_proxy cleanup passed';
