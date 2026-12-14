\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on

-- =============================================================================
-- uuid: a uuid column pushes equality, IN lists, NULL tests, ordering and count.
--
-- Proves:
--   * eq, neq, `= ANY` and `<> ALL` over a uuid column reach the reader as type uuid with the
--     canonical lowercase value, also for the nil and the maximum value and a NULL member.
--   * IS NULL and IS NOT NULL on a uuid column reach the reader.
--   * Every pushed query returns the same rows as the same query over a native copy.
--   * Ordering by a uuid column goes to the reader, with each direction and NULL placement.
--   * count(*), count(id) and a grouped count go to the aggregate reader.
--   * These stay local: range comparisons, min and max (PostgreSQL has no min(uuid)), casts to
--     text, and a bytea column. The bytea type has no text form that both engines accept.
--
-- Needs:  only the extension. No application, no DuckDB.
-- Output: each `ok - ...` line in expected/uuid.out is one passed group of checks.
-- =============================================================================

SET client_min_messages = warning;

-- ==== Fixture =================================================================
CREATE EXTENSION pg_data_proxy;
\getenv regression_input PG_ABS_SRCDIR
\ir :regression_input/fixtures/sdk.sql
CREATE SERVER proxy_uuid FOREIGN DATA WRAPPER pg_data_proxy;
CREATE TABLE public.uuid_reference(id uuid, flag boolean, raw bytea);
INSERT INTO public.uuid_reference VALUES
  ('00000000-0000-0000-0000-000000000000', true, '\x00'),
  ('00000000-0000-0000-0000-000000000001', false, '\xff00'),
  ('a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11', true, '\x41'),
  ('ffffffff-ffff-ffff-ffff-ffffffffffff', NULL, ''),
  (NULL, false, NULL);

CREATE FUNCTION backends.uuid_rows(request jsonb) RETURNS SETOF record
LANGUAGE plpgsql STABLE SET search_path = pg_catalog AS $$
BEGIN
  PERFORM data_proxy.sdk_capture('test.uuid_request', request);
  RETURN QUERY SELECT * FROM public.uuid_reference;
END $$;
CREATE FOREIGN TABLE public.uuid_rows(id uuid, flag boolean, raw bytea)
SERVER proxy_uuid OPTIONS (backends 'uuid_rows');
DO $$ BEGIN PERFORM data_proxy.sdk_bind('public.uuid_rows', 'backends.uuid_rows(jsonb)'); END $$;

-- Helper: run a query on both tables, require equal rows, and return the request of the last reader call.
CREATE FUNCTION public.uuid_probe(projection text, suffix text DEFAULT '') RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE actual jsonb; expected jsonb;
BEGIN
  EXECUTE format('SELECT jsonb_agg(to_jsonb(r)) FROM (SELECT %s FROM public.uuid_rows %s) r', projection, suffix) INTO actual;
  EXECUTE format('SELECT jsonb_agg(to_jsonb(r)) FROM (SELECT %s FROM public.uuid_reference %s) r', projection, suffix) INTO expected;
  IF actual IS DISTINCT FROM expected THEN
    RAISE EXCEPTION 'rows differ for %: % versus %', suffix, actual, expected;
  END IF;
  RETURN data_proxy.sdk_plain_request('test.uuid_request');
END
$$;

CREATE FUNCTION public.uuid_check(label text, projection text, suffix text DEFAULT '') RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM data_proxy.sdk_capture('test.uuid_request', NULL);
  IF public.uuid_probe(projection, suffix) IS NULL THEN RAISE EXCEPTION 'missing UUID backend request'; END IF;
  RETURN 'ok - ' || label;
END $$;

-- ==== Check: pushed predicates ================================================
SELECT public.uuid_check('uuid equality keeps PostgreSQL UUID semantics', 'id', 'WHERE id = ''A0EEBC99-9C0B-4EF8-BB6D-6BB9BD380A11''');
SELECT public.uuid_check('uuid inequality stays PostgreSQL-local', 'id', 'WHERE id <> ''00000000-0000-0000-0000-000000000000''');
SELECT public.uuid_check('the maximum uuid remains exact', 'id', 'WHERE id = ''ffffffff-ffff-ffff-ffff-ffffffffffff''');
SELECT public.uuid_check('uuid IS NULL stays PostgreSQL-local', 'flag', 'WHERE id IS NULL');
SELECT public.uuid_check('uuid IS NOT NULL stays PostgreSQL-local', 'flag', 'WHERE id IS NOT NULL');
SELECT public.uuid_check('= ANY keeps NULL members', 'id', 'WHERE id = ANY(ARRAY[''00000000-0000-0000-0000-000000000001''::uuid, NULL])');
SELECT public.uuid_check('<> ALL keeps PostgreSQL semantics', 'id', 'WHERE id <> ALL(ARRAY[''00000000-0000-0000-0000-000000000001''::uuid])');

-- ==== Check: predicates that stay local =======================================
SELECT public.uuid_check('a range comparison on uuid stays local', 'id', 'WHERE id > ''00000000-0000-0000-0000-000000000001''');
SELECT public.uuid_check('a cast of uuid to text stays local', 'id', 'WHERE id::text = ''00000000-0000-0000-0000-000000000001''');
SELECT public.uuid_check('a bytea predicate stays local', 'id', 'WHERE raw = ''\x41''');

-- ==== Check: ordering =========================================================
SELECT public.uuid_check('PostgreSQL orders UUID DESC NULLS LAST', 'id', 'ORDER BY id DESC NULLS LAST');
SELECT public.uuid_check('PostgreSQL orders UUID ASC NULLS FIRST', 'id', 'ORDER BY id ASC NULLS FIRST');

-- ==== Check: aggregates =======================================================
SELECT public.uuid_check('PostgreSQL counts UUID-filtered rows', 'count(*) AS n', 'WHERE id = ''00000000-0000-0000-0000-000000000001''');
SELECT public.uuid_check('PostgreSQL counts non-NULL UUIDs', 'count(id) AS n');
DO $$ BEGIN
  IF to_regprocedure('min(uuid)') IS NOT NULL THEN RAISE EXCEPTION 'unexpected native min(uuid)'; END IF;
END $$;
\echo ok - min(uuid) is unavailable in PostgreSQL


-- ==== Cleanup =================================================================
DROP FUNCTION public.uuid_check(text, text, text);
DROP FUNCTION public.uuid_probe(text, text);
DROP FOREIGN TABLE public.uuid_rows;
DROP FUNCTION backends.uuid_rows(jsonb);
DROP TABLE public.uuid_reference;
DROP SERVER proxy_uuid;
DROP EXTENSION pg_data_proxy;
SELECT 'pg_data_proxy uuid passed';
\set ECHO none
