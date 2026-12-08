\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
SET client_min_messages = warning;
CREATE EXTENSION pg_data_proxy;
CREATE SERVER pg_data_proxy_test FOREIGN DATA WRAPPER pg_data_proxy;

-- Return the real types, with JSON as text, as generated readers do.
-- The scan converts the text of each value under the foreign table typmods.
CREATE FUNCTION data_proxy.test_types(jsonb)
RETURNS TABLE(flag boolean, amount numeric, payload text, stamp timestamp)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
  SELECT true, 12.50, '{"key":[1,null,"á"]}', timestamp '2026-01-02 03:04:05'
$$;
CREATE FOREIGN TABLE public.fdw_types(flag boolean, obsolete text, amount numeric(8,2), payload jsonb, stamp timestamp)
SERVER pg_data_proxy_test OPTIONS (read_function 'data_proxy.test_types');
ALTER FOREIGN TABLE public.fdw_types DROP COLUMN obsolete;
SELECT flag AND amount = 12.50 AND payload = '{"key":[1,null,"á"]}'::jsonb
  AND stamp = timestamp '2026-01-02 03:04:05' AS typed_rows FROM public.fdw_types;

-- Produce enough payload to force the FDW tuplestore beyond the test work_mem.
CREATE FUNCTION data_proxy.test_spill(jsonb)
RETURNS TABLE(id bigint, payload text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
  SELECT n::bigint, repeat('x', 1024) FROM generate_series(1, 5000) AS n
$$;
CREATE FOREIGN TABLE public.fdw_spill(id bigint, payload text)
SERVER pg_data_proxy_test OPTIONS (read_function 'data_proxy.test_spill');
SET work_mem = '64kB';
SELECT count(*) = 5000 AND sum(id) = 12502500 AND sum(length(payload)) = 5120000 AS spilled_rows FROM public.fdw_spill;
RESET work_mem;

-- Exercise cleanup after an executor returns an incompatible tuple shape.
CREATE FUNCTION data_proxy.test_shape(jsonb)
RETURNS TABLE(id bigint) LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog AS 'SELECT 1::bigint';
CREATE FOREIGN TABLE public.fdw_bad_shape(id bigint, extra text)
SERVER pg_data_proxy_test OPTIONS (read_function 'data_proxy.test_shape');
DO $$
BEGIN
  BEGIN
    PERFORM * FROM public.fdw_bad_shape;
    RAISE EXCEPTION 'wrong executor shape succeeded';
  EXCEPTION WHEN datatype_mismatch THEN
    NULL;
  END;
END
$$;
SELECT count(*) = 1 AS after_error FROM public.fdw_types;

ALTER FUNCTION data_proxy.test_types(jsonb) SECURITY INVOKER;
DO $$
BEGIN
  BEGIN
    PERFORM * FROM public.fdw_types;
    RAISE EXCEPTION 'changed executor security was not revalidated';
  EXCEPTION WHEN insufficient_privilege THEN
    NULL;
  END;
END
$$;
ALTER FUNCTION data_proxy.test_types(jsonb) SECURITY DEFINER;
SELECT count(*) = 1 AS after_revalidation FROM public.fdw_types;

-- A cancelled reader must release SPI state and leave the backend usable.
CREATE FUNCTION data_proxy.test_slow(jsonb) RETURNS TABLE(id bigint)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog AS 'SELECT 1::bigint FROM pg_sleep(10)';
CREATE FOREIGN TABLE public.fdw_slow(id bigint) SERVER pg_data_proxy_test
OPTIONS (read_function 'data_proxy.test_slow');
SET statement_timeout = '100ms';
\set VERBOSITY sqlstate
\set ON_ERROR_STOP off
SELECT * FROM public.fdw_slow;
\set ON_ERROR_STOP on
\set VERBOSITY default
RESET statement_timeout;
SELECT count(*) = 1 AS after_cancel FROM public.fdw_types;
DROP FOREIGN TABLE public.fdw_slow;
DROP FUNCTION data_proxy.test_slow(jsonb);

DROP FOREIGN TABLE public.fdw_bad_shape;
DROP FOREIGN TABLE public.fdw_spill;
DROP FOREIGN TABLE public.fdw_types;
DROP FUNCTION data_proxy.test_shape(jsonb);
DROP FUNCTION data_proxy.test_spill(jsonb);
DROP FUNCTION data_proxy.test_types(jsonb);
DROP SERVER pg_data_proxy_test;
DROP EXTENSION pg_data_proxy;
SELECT 'pg_data_proxy lifecycle passed';
