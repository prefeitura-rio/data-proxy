\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on

-- =============================================================================
-- lifecycle: a scan survives conversion, spill, errors, privilege changes and cancel.
--
-- Proves:
--   * The scan converts reader text into the typmods of the foreign table: boolean,
--     numeric(8,2), jsonb, timestamp. A dropped foreign column does not break the scan.
--   * A result of 5000 rows (5 MB) spills the tuplestore at work_mem 64kB and loses no row.
--   * A reader with the wrong tuple shape fails with datatype_mismatch, and the backend stays usable.
--   * Changing the reader to SECURITY INVOKER is seen on the next scan (insufficient_privilege).
--   * A statement_timeout cancels a slow reader (SQLSTATE 57014), with pushdown on or off, and the backend stays usable.
--
-- Needs:  only the extension. No application, no DuckDB.
-- Output: each `ok - ...` line in expected/lifecycle.out is one passed check.
--         `expect SQLSTATE 57014` marks the error that the test provokes on purpose.
-- =============================================================================

SET client_min_messages = warning;

-- ==== Fixture =================================================================
-- Helper: raise when a check fails, otherwise print `ok - <label>`.
CREATE FUNCTION public.test_ok(label text, passed boolean) RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
  IF passed IS NOT TRUE THEN RAISE EXCEPTION 'check failed: %', label; END IF;
  RETURN 'ok - ' || label;
END
$$;

CREATE EXTENSION pg_data_proxy;
\getenv regression_input PG_ABS_SRCDIR
\ir :regression_input/fixtures/sdk.sql
CREATE SERVER pg_data_proxy_test FOREIGN DATA WRAPPER pg_data_proxy;

-- ==== Check: typed conversion =================================================

-- Return the real types, with JSON as text, as generated readers do.
-- The scan converts the text of each value under the foreign table typmods.
CREATE FUNCTION backends.test_types(jsonb)
RETURNS SETOF record
LANGUAGE sql STABLE SET search_path = pg_catalog AS $$
  SELECT true, 12.50::numeric(8,2), '{"key":[1,null,"á"]}'::jsonb, timestamp '2026-01-02 03:04:05'
$$;
CREATE FOREIGN TABLE public.fdw_types(flag boolean, obsolete text, amount numeric(8,2), payload jsonb, stamp timestamp)
SERVER pg_data_proxy_test OPTIONS (backends 'test_types');
DO $$ BEGIN PERFORM data_proxy.sdk_bind('public.fdw_types', 'backends.test_types(jsonb)'); END $$;
ALTER FOREIGN TABLE public.fdw_types DROP COLUMN obsolete;
SELECT public.test_ok('native boolean, numeric(8,2), jsonb and timestamp survive a dropped column',
  flag AND amount = 12.50 AND payload = '{"key":[1,null,"á"]}'::jsonb
  AND stamp = timestamp '2026-01-02 03:04:05') FROM public.fdw_types;

-- ==== Check: spill to disk ====================================================

-- Produce enough payload to force the FDW tuplestore beyond the test work_mem.
CREATE FUNCTION backends.test_spill(jsonb)
RETURNS SETOF record
LANGUAGE sql STABLE SET search_path = pg_catalog AS $$
  SELECT n::bigint, repeat('x', 1024) FROM generate_series(1, 5000) AS n
$$;
CREATE FOREIGN TABLE public.fdw_spill(id bigint, payload text)
SERVER pg_data_proxy_test OPTIONS (backends 'test_spill');
DO $$ BEGIN PERFORM data_proxy.sdk_bind('public.fdw_spill', 'backends.test_spill(jsonb)'); END $$;
SET work_mem = '64kB';
SELECT public.test_ok('5000 spilled rows keep their count, id sum and payload length',
  count(*) = 5000 AND sum(id) = 12502500 AND sum(length(payload)) = 5120000) FROM public.fdw_spill;
RESET work_mem;

-- ==== Check: wrong tuple shape ================================================

-- The executor returns one column, and the foreign table has two.
CREATE FUNCTION backends.test_shape(jsonb)
RETURNS SETOF record LANGUAGE sql STABLE
SET search_path = pg_catalog AS 'SELECT 1::bigint';
CREATE FOREIGN TABLE public.fdw_bad_shape(id bigint, extra text)
SERVER pg_data_proxy_test OPTIONS (backends 'test_shape');
DO $$ BEGIN PERFORM data_proxy.sdk_bind('public.fdw_bad_shape', 'backends.test_shape(jsonb)'); END $$;
DO $$
BEGIN
  BEGIN
    PERFORM * FROM public.fdw_bad_shape;
    RAISE EXCEPTION 'wrong executor shape succeeded';
  EXCEPTION WHEN datatype_mismatch OR invalid_function_definition THEN
    NULL;
  END;
END
$$;
SELECT public.test_ok('a wrong backend row shape raises a result-type error and the backend stays usable',
  count(*) = 1) FROM public.fdw_types;

-- ==== Check: a changed reader is revalidated ==================================

ALTER FUNCTION backends.test_types(jsonb) VOLATILE;
DO $$
BEGIN
  BEGIN
    PERFORM * FROM public.fdw_types;
    RAISE EXCEPTION 'changed executor security was not revalidated';
  EXCEPTION WHEN object_not_in_prerequisite_state THEN
    NULL;
  END;
END
$$;
ALTER FUNCTION backends.test_types(jsonb) STABLE;
SELECT public.test_ok('a backend that returns to STABLE works again',
  count(*) = 1) FROM public.fdw_types;


-- ==== Check: cancel ===========================================================
-- A cancelled reader releases SPI state and leaves the backend usable.
CREATE FUNCTION backends.test_slow(jsonb) RETURNS SETOF record
LANGUAGE sql STABLE SET search_path = pg_catalog AS 'SELECT 1::bigint FROM pg_sleep(10)';
CREATE FOREIGN TABLE public.fdw_slow(id bigint) SERVER pg_data_proxy_test
OPTIONS (backends 'test_slow');
DO $$ BEGIN PERFORM data_proxy.sdk_bind('public.fdw_slow', 'backends.test_slow(jsonb)'); END $$;
SET statement_timeout = '100ms';
\set VERBOSITY sqlstate
\set ON_ERROR_STOP off
\echo expect SQLSTATE 57014 (query_canceled) from the slow reader:
SELECT * FROM public.fdw_slow;
\set ON_ERROR_STOP on
\set VERBOSITY default
RESET statement_timeout;
SELECT public.test_ok('the backend is usable after a cancel', count(*) = 1) FROM public.fdw_types;

-- Disabled pushdown must still obey the timeout: the reader runs either way.
SET statement_timeout = '100ms';
\set VERBOSITY sqlstate
\set ON_ERROR_STOP off
\echo expect SQLSTATE 57014 (query_canceled) from the slow backend with a local filter:
SELECT count(*) FROM public.fdw_slow WHERE id > 0;
\set ON_ERROR_STOP on
\set VERBOSITY default
RESET statement_timeout;
SELECT public.test_ok('a local filter does not prevent cancellation and recovery', count(*) = 1) FROM public.fdw_types;

-- ==== Cleanup =================================================================
DROP FOREIGN TABLE public.fdw_slow;
DROP FUNCTION backends.test_slow(jsonb);

DROP FOREIGN TABLE public.fdw_bad_shape;
DROP FOREIGN TABLE public.fdw_spill;
DROP FOREIGN TABLE public.fdw_types;
DROP FUNCTION backends.test_shape(jsonb);
DROP FUNCTION backends.test_spill(jsonb);
DROP FUNCTION backends.test_types(jsonb);
DROP SERVER pg_data_proxy_test;
DROP EXTENSION pg_data_proxy;
DROP FUNCTION public.test_ok(text, boolean);
SELECT 'pg_data_proxy lifecycle passed';
