\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages = warning;
CREATE EXTENSION pg_data_proxy;
CREATE SERVER pg_data_proxy_test FOREIGN DATA WRAPPER pg_data_proxy;

-- Build readers that produce many rows and then fail, hang or return a value that cannot convert.
CREATE FUNCTION data_proxy.clean_ok(jsonb) RETURNS TABLE(id bigint, payload text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
  SELECT n::bigint, repeat('x', 1024) FROM generate_series(1, 5000) AS n
$$;
-- The 3,001st row raises an error after the tuplestore holds spilled rows.
CREATE FUNCTION data_proxy.clean_error(jsonb) RETURNS TABLE(id bigint, payload text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
BEGIN
  RETURN QUERY SELECT n::bigint, repeat('x', 1024) FROM generate_series(1, 3000) AS n;
  RAISE EXCEPTION 'reader failed after rows' USING ERRCODE = 'P0001';
END $$;
-- The reader returns text for a jsonb column, and the last value is not valid JSON.
-- The descriptor allows this pair, so the failure comes from the jsonb input function after stored rows.
CREATE FUNCTION data_proxy.clean_bad_value(jsonb) RETURNS TABLE(id bigint, payload text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
  SELECT n::bigint, CASE WHEN n = 3000 THEN '{broken' ELSE '{"k":' || n || ',"pad":"' || repeat('x', 1000) || '"}' END
  FROM generate_series(1, 3000) AS n
$$;
-- The reader sleeps after producing its rows, so a timeout fires with a loaded result set.
CREATE FUNCTION data_proxy.clean_slow(jsonb) RETURNS TABLE(id bigint, payload text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
BEGIN
  RETURN QUERY SELECT n::bigint, repeat('x', 1024) FROM generate_series(1, 3000) AS n;
  PERFORM pg_sleep(10);
END $$;

CREATE FOREIGN TABLE public.clean_ok(id bigint, payload text) SERVER pg_data_proxy_test OPTIONS (read_function 'data_proxy.clean_ok');
CREATE FOREIGN TABLE public.clean_error(id bigint, payload text) SERVER pg_data_proxy_test OPTIONS (read_function 'data_proxy.clean_error');
CREATE FOREIGN TABLE public.clean_bad_value(id bigint, payload jsonb) SERVER pg_data_proxy_test OPTIONS (read_function 'data_proxy.clean_bad_value');
CREATE FOREIGN TABLE public.clean_slow(id bigint, payload text) SERVER pg_data_proxy_test OPTIONS (read_function 'data_proxy.clean_slow');

-- Count the backend's allocated memory, so a leak anywhere shows as growth.
CREATE FUNCTION data_proxy.clean_bytes() RETURNS bigint LANGUAGE sql AS
  'SELECT sum(total_bytes)::bigint FROM pg_backend_memory_contexts';

-- Require a SQLSTATE without a subtransaction. The helper runs in one block per statement.
CREATE FUNCTION data_proxy.clean_expect(command text, expected_state text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  BEGIN
    EXECUTE command;
  EXCEPTION WHEN OTHERS THEN
    IF SQLSTATE = expected_state THEN RETURN; END IF;
    RAISE EXCEPTION 'unexpected % (%) for %', SQLSTATE, SQLERRM, command;
  END;
  RAISE EXCEPTION 'command did not fail: %', command;
END $$;

SET work_mem = '64kB';

-- A reader that fails after spilled rows leaves the backend usable and the next scan complete.
SELECT data_proxy.clean_expect('SELECT count(*) FROM public.clean_error', 'P0001');
SELECT count(*) = 5000 AND sum(id) = 12502500 AS after_reader_error FROM public.clean_ok;

-- A value that cannot convert fails after rows were stored, with the input function's SQLSTATE.
SELECT data_proxy.clean_expect('SELECT count(*) FROM public.clean_bad_value', '22P02');
SELECT count(*) = 5000 AS after_bad_value FROM public.clean_ok;

-- A timeout after the rows exist cancels the scan and frees them.
SET statement_timeout = '300ms';
\set VERBOSITY sqlstate
\set ON_ERROR_STOP off
SELECT count(*) FROM public.clean_slow;
\set ON_ERROR_STOP on
\set VERBOSITY default
RESET statement_timeout;
SELECT count(*) = 5000 AS after_timeout FROM public.clean_ok;

-- A nested loop rescans a spilled scan, and every rescan returns the complete rows.
SET enable_hashjoin = off;
SET enable_mergejoin = off;
SET enable_material = off;
SELECT count(*) = 15000 AND sum(f.id) = 3 * 12502500 AND sum(length(f.payload)) = 3 * 5120000 AS rescans_under_spill
FROM generate_series(1, 3) AS outer_rows
CROSS JOIN LATERAL (SELECT id, payload FROM public.clean_ok OFFSET outer_rows * 0) AS f;
RESET enable_hashjoin;
RESET enable_mergejoin;
RESET enable_material;

-- A limit stops the read early. The scan is still complete in the next statement and holds nothing.
SELECT count(*) = 10 AS limited FROM (SELECT * FROM public.clean_ok LIMIT 10) l;
SELECT count(*) = 5000 AS after_limit FROM public.clean_ok;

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
RESET work_mem;

DROP TABLE data_proxy.clean_growth;
DROP FOREIGN TABLE public.clean_ok, public.clean_error, public.clean_bad_value, public.clean_slow;
DROP FUNCTION data_proxy.clean_ok(jsonb), data_proxy.clean_error(jsonb), data_proxy.clean_bad_value(jsonb), data_proxy.clean_slow(jsonb),
  data_proxy.clean_bytes(), data_proxy.clean_expect(text, text);
DROP SERVER pg_data_proxy_test;
DROP EXTENSION pg_data_proxy;
\o
SELECT 'pg_data_proxy cleanup passed';
