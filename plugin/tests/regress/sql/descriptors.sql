\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on

-- =============================================================================
-- descriptors: the scan checks the reader's columns against the foreign table.
--
-- Proves:
--   * A valid reader keeps its conversions: numeric(5,2) rounding, jsonb parsing,
--     a dropped foreign column, a column collation.
--   * A reader with swapped, retyped, renamed or integer-for-bigint columns fails with
--     42804 before any row, also when the result is empty.
--   * Matching types are copied and other types convert through text. The result equals
--     the reader for 4 rows with edge values: NaN, infinity, BC dates, NULLs, TOAST values.
--   * A domain, a varchar(3) overflow (22001) and a timestamp(0) typmod work as PostgreSQL does.
--   * A prepared statement sees a reader that is dropped and recreated with another type.
--
-- Needs:  only the extension. No application, no DuckDB.
-- Output: each `ok - ...` line in expected/descriptors.out is one passed group of checks.
-- =============================================================================

-- Silence query output. \echo labels still print, because \echo ignores \o.
\o /dev/null
SET client_min_messages = warning;

-- ==== Fixture =================================================================
CREATE EXTENSION pg_data_proxy;
CREATE SERVER pg_data_proxy_test FOREIGN DATA WRAPPER pg_data_proxy;

-- Helper: run a command and require its SQLSTATE and a message pattern.
CREATE FUNCTION data_proxy.test_expect(command text, expected_state text, pattern text)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  BEGIN
    EXECUTE command;
  EXCEPTION WHEN OTHERS THEN
    IF SQLSTATE = expected_state AND SQLERRM LIKE pattern THEN
      RETURN;
    END IF;
    RAISE EXCEPTION 'unexpected error % (%) for: %', SQLSTATE, SQLERRM, command;
  END;
  RAISE EXCEPTION 'command did not fail: %', command;
END
$$;

-- Helper: create a trusted reader from a column list and a query body.
CREATE FUNCTION data_proxy.test_reader(name text, columns text, body text)
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE format(
    'CREATE FUNCTION data_proxy.%I(jsonb) RETURNS TABLE(%s) LANGUAGE sql STABLE SECURITY DEFINER '
    'SET search_path = pg_catalog AS %L', name, columns, body);
END
$$;

-- Reader and foreign table pairs for the checks below. d_* names say what each pair tests:
--   valid, overflow, dropped, collate: accepted (conversion rules)
--   swapped, retyped, empty, renamed, integer, text_numeric, replaced: rejected (mismatch)
SELECT data_proxy.test_reader('d_valid', 'id bigint, label text, amount numeric, body text',
  $$SELECT * FROM (VALUES (1::bigint, 'a'::text, 1.239::numeric, '{"k":[1]}'::text),
    (2::bigint, NULL::text, NULL::numeric, NULL::text)) AS v$$);
CREATE FOREIGN TABLE public.d_valid(id bigint, label text, amount numeric(5,2), body jsonb)
SERVER pg_data_proxy_test OPTIONS (read_function 'data_proxy.d_valid');
SELECT data_proxy.test_reader('d_overflow', 'amount numeric', 'SELECT 1234.5::numeric');
CREATE FOREIGN TABLE public.d_overflow(amount numeric(5,2))
SERVER pg_data_proxy_test OPTIONS (read_function 'data_proxy.d_overflow');
SELECT data_proxy.test_reader('d_dropped', 'id bigint, label text',
  $$SELECT 1::bigint, 'kept'::text$$);
CREATE FOREIGN TABLE public.d_dropped(id bigint, junk text, label text)
SERVER pg_data_proxy_test OPTIONS (read_function 'data_proxy.d_dropped');
ALTER FOREIGN TABLE public.d_dropped DROP COLUMN junk;
SELECT data_proxy.test_reader('d_collate', 'label text', $$SELECT * FROM (VALUES ('a'::text), ('B'::text)) AS v$$);
CREATE FOREIGN TABLE public.d_collate(label text COLLATE "C")
SERVER pg_data_proxy_test OPTIONS (read_function 'data_proxy.d_collate');

-- Incompatible readers must fail before any row, including an empty result.
SELECT data_proxy.test_reader('d_swapped', 'b text, a text', $$SELECT 'x'::text, 'y'::text$$);
CREATE FOREIGN TABLE public.d_swapped(a text, b text)
SERVER pg_data_proxy_test OPTIONS (read_function 'data_proxy.d_swapped');
SELECT data_proxy.test_reader('d_retyped', 'id text', $$SELECT '1'::text$$);
CREATE FOREIGN TABLE public.d_retyped(id bigint)
SERVER pg_data_proxy_test OPTIONS (read_function 'data_proxy.d_retyped');
SELECT data_proxy.test_reader('d_empty', 'id text', 'SELECT NULL::text WHERE false');
CREATE FOREIGN TABLE public.d_empty(id bigint)
SERVER pg_data_proxy_test OPTIONS (read_function 'data_proxy.d_empty');
SELECT data_proxy.test_reader('d_renamed', 'identifier bigint', 'SELECT 1::bigint');
CREATE FOREIGN TABLE public.d_renamed(id bigint)
SERVER pg_data_proxy_test OPTIONS (read_function 'data_proxy.d_renamed');
SELECT data_proxy.test_reader('d_integer', 'id integer', 'SELECT 1');
CREATE FOREIGN TABLE public.d_integer(id bigint)
SERVER pg_data_proxy_test OPTIONS (read_function 'data_proxy.d_integer');
SELECT data_proxy.test_reader('d_text_numeric', 'amount text', $$SELECT '1.5'::text$$);
CREATE FOREIGN TABLE public.d_text_numeric(amount numeric)
SERVER pg_data_proxy_test OPTIONS (read_function 'data_proxy.d_text_numeric');
SELECT data_proxy.test_reader('d_replaced', 'id bigint', 'SELECT 1::bigint');
CREATE FOREIGN TABLE public.d_replaced(id bigint)
SERVER pg_data_proxy_test OPTIONS (read_function 'data_proxy.d_replaced');

-- ==== Check: accepted and rejected readers ====================================

DO $$
DECLARE
  value jsonb;
BEGIN
  SELECT jsonb_agg(to_jsonb(t) ORDER BY id) INTO value FROM public.d_valid AS t;
  IF value <> '[{"id":1,"label":"a","amount":1.24,"body":{"k":[1]}},{"id":2,"label":null,"amount":null,"body":null}]'::jsonb THEN
    RAISE EXCEPTION 'valid reader changed: %', value;
  END IF;
  PERFORM data_proxy.test_expect('SELECT * FROM public.d_overflow', '22003', '%numeric field overflow%');
  SELECT jsonb_agg(to_jsonb(t)) INTO value FROM public.d_dropped AS t;
  IF value <> '[{"id":1,"label":"kept"}]'::jsonb THEN
    RAISE EXCEPTION 'dropped foreign column broke the reader: %', value;
  END IF;
  IF (SELECT string_agg(label, ',' ORDER BY label) FROM public.d_collate) <> 'B,a' THEN
    RAISE EXCEPTION 'foreign column collation was not applied';
  END IF;
  PERFORM data_proxy.test_expect('SELECT * FROM public.d_swapped', '42804', '%reader column 1 "b"%foreign table column "a"%');
  PERFORM data_proxy.test_expect('SELECT * FROM public.d_retyped', '42804', '%reader column 1 "id"%foreign table column "id"%');
  PERFORM data_proxy.test_expect('SELECT * FROM public.d_empty', '42804', '%reader column 1 "id"%foreign table column "id"%');
  PERFORM data_proxy.test_expect('SELECT * FROM public.d_renamed', '42804', '%reader column 1 "identifier"%foreign table column "id"%');
  PERFORM data_proxy.test_expect('SELECT * FROM public.d_integer', '42804', '%reader column 1 "id"%foreign table column "id"%');
  PERFORM data_proxy.test_expect('SELECT * FROM public.d_text_numeric', '42804', '%reader column 1 "amount"%foreign table column "amount"%');
  -- A reader that returns no column also fails, with the existing width message.
  PERFORM data_proxy.test_expect('SELECT count(*) FROM public.d_swapped', '42804', '%reader column 1 "b"%');
END
$$;
\echo ok - a valid reader keeps numeric(5,2) rounding, jsonb parsing, dropped columns and collation
\echo ok - numeric overflow raises 22003
\echo ok - swapped, retyped, empty, renamed, integer and text-for-numeric readers raise 42804


-- ==== Check: copy and conversion ==============================================
-- The scan copies matching types and converts the rest through text. Both must equal the reader.
CREATE TABLE public.d_toast_source(id bigint, big text);
ALTER TABLE public.d_toast_source ALTER COLUMN big SET STORAGE EXTERNAL;
INSERT INTO public.d_toast_source SELECT 1, string_agg(md5(g::text), '') FROM generate_series(1, 9000) g;
CREATE DOMAIN public.d_positive AS bigint NOT NULL CHECK (VALUE > 0);
CREATE TYPE public.d_mood AS ENUM ('sad', 'ok');

SELECT data_proxy.test_reader('d_copy',
  'id bigint, flag boolean, label text, big text, ext text, amount numeric, day date, stamp timestamp, zoned timestamptz, '
  'ratio float8, small float4, tag uuid, raw bytea, span interval, words text[], mood public.d_mood, payload text',
  $$SELECT * FROM (VALUES
    (1::bigint, true, 'plain'::text, (SELECT string_agg(md5(g::text), '') FROM generate_series(1, 7000) g), (SELECT big FROM public.d_toast_source),
      123456789012345678901234567890.123456789::numeric, date '2026-03-08', timestamp '2026-03-08 01:02:03.456789',
      timestamptz '2026-03-08 02:30:00+00', 0.1::float8 + 0.2::float8, 0.1::float4,
      '00000000-0000-0000-0000-00000000000a'::uuid, '\x00ff10'::bytea, interval '1 mon 2 days 3 hours', ARRAY['a', NULL, 'b,c'], 'ok'::public.d_mood,
      '{"a": [1, 2, {"b": null}], "u": "á😀"}'::text),
    (2::bigint, false, ''::text, ''::text, ''::text,
      'NaN'::numeric, date 'infinity', timestamp '-infinity', timestamptz 'infinity',
      '-0'::float8, 'NaN'::float4, NULL::uuid, ''::bytea, interval '-1 day', ARRAY[]::text[], 'sad'::public.d_mood, '[]'::text),
    (3::bigint, NULL::boolean, NULL::text, NULL::text, NULL::text, NULL::numeric, NULL::date, NULL::timestamp, NULL::timestamptz,
      NULL::float8, NULL::float4, NULL::uuid, NULL::bytea, NULL::interval, NULL::text[], NULL::public.d_mood, NULL::text),
    (9223372036854775807::bigint, true, 'á😀'::text, 'x'::text, 'y'::text, -0.0000001::numeric, date '4713-01-01 BC',
      timestamp '294276-12-31 23:59:59.999999', timestamptz '4713-01-01 00:00:00+00 BC',
      'Infinity'::float8, '-Infinity'::float4, 'ffffffff-ffff-ffff-ffff-ffffffffffff'::uuid, '\xdeadbeef'::bytea,
      interval '178000000 years', ARRAY['x'], 'ok'::public.d_mood, '{}'::text)) AS v$$);
CREATE FOREIGN TABLE public.d_copy(id bigint, flag boolean, label text, big text, ext text, amount numeric, day date, stamp timestamp,
  zoned timestamptz, ratio float8, small float4, tag uuid, raw bytea, span interval, words text[], mood public.d_mood, payload jsonb)
SERVER pg_data_proxy_test OPTIONS (read_function 'data_proxy.d_copy');

-- Rows that need text conversion: a typmod, a domain with NOT NULL, and a bounded varchar.
CREATE FUNCTION data_proxy.d_domain(jsonb) RETURNS TABLE(id public.d_positive) LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog AS 'SELECT 5::public.d_positive';
CREATE FOREIGN TABLE public.d_domain(id public.d_positive) SERVER pg_data_proxy_test OPTIONS (read_function 'data_proxy.d_domain');
SELECT data_proxy.test_reader('d_varchar', 'label varchar', $$SELECT 'abcd'::varchar$$);
CREATE FOREIGN TABLE public.d_varchar(label varchar(3)) SERVER pg_data_proxy_test OPTIONS (read_function 'data_proxy.d_varchar');
SELECT data_proxy.test_reader('d_stamp', 'stamp timestamp', $$SELECT timestamp '2026-01-01 00:00:00.123456'$$);
CREATE FOREIGN TABLE public.d_stamp(stamp timestamp(0)) SERVER pg_data_proxy_test OPTIONS (read_function 'data_proxy.d_stamp');

SET TimeZone = 'Asia/Kolkata';
DO $$
DECLARE
  foreign_rows text[];
  reader_rows text[];
BEGIN
  SELECT array_agg(r::text ORDER BY id) INTO foreign_rows FROM public.d_copy AS r;
  SELECT array_agg(r::text ORDER BY id) INTO reader_rows FROM data_proxy.d_copy('{}'::jsonb) AS r;
  IF array_length(foreign_rows, 1) <> 4 OR foreign_rows IS DISTINCT FROM reader_rows THEN
    RAISE EXCEPTION 'foreign scan changed reader values: % versus %', foreign_rows, reader_rows;
  END IF;
  IF (SELECT length(big) FROM public.d_copy WHERE id = 1) <> 224000 OR (SELECT length(ext) FROM public.d_copy WHERE id = 1) <> 288000 THEN
    RAISE EXCEPTION 'long values changed length';
  END IF;
  IF (SELECT payload FROM public.d_copy WHERE id = 1) IS DISTINCT FROM '{"a": [1, 2, {"b": null}], "u": "á😀"}'::jsonb THEN
    RAISE EXCEPTION 'jsonb conversion changed';
  END IF;
  IF (SELECT amount::text FROM public.d_valid WHERE id = 1) <> '1.24' THEN
    RAISE EXCEPTION 'numeric typmod rounding changed';
  END IF;
  PERFORM data_proxy.test_expect('SELECT * FROM public.d_varchar', '22001', '%value too long for type character varying(3)%');
  IF (SELECT stamp FROM public.d_stamp) IS DISTINCT FROM timestamp '2026-01-01 00:00:00' THEN
    RAISE EXCEPTION 'timestamp precision typmod was not applied: %', (SELECT stamp FROM public.d_stamp);
  END IF;
  IF (SELECT id FROM public.d_domain) <> 5 THEN
    RAISE EXCEPTION 'domain value changed';
  END IF;
END
$$;
\echo ok - 4 rows of edge values equal the reader output, also under TimeZone Asia/Kolkata
\echo ok - values of 224000 and 288000 bytes keep their length, and jsonb keeps its content
\echo ok - varchar(3) overflow raises 22001, timestamp(0) rounds, and a NOT NULL domain works
RESET TimeZone;


-- ==== Check: rows equal the native table ======================================
-- A reader of text for a jsonb column, a numeric typmod coercion, a domain with a CHECK, and a dropped column in the middle
-- of the foreign table. Each scan must return the rows that an INSERT into a native twin stores.
SELECT data_proxy.test_reader('d_twin', 'id bigint, body text, amount numeric, score public.d_positive, tail text',
  $$VALUES (1::bigint, '{"b": [1, 2], "a": 1}'::text, 1.005::numeric, 5::public.d_positive, 'x'::text),
           (2, NULL, 99.994, 7, NULL)$$);
CREATE FOREIGN TABLE public.d_twin(id bigint, gone integer, body jsonb, amount numeric(5,2), score public.d_positive, tail text)
SERVER pg_data_proxy_test OPTIONS (read_function 'data_proxy.d_twin');
ALTER FOREIGN TABLE public.d_twin DROP COLUMN gone;
CREATE TABLE public.d_twin_native(id bigint, body jsonb, amount numeric(5,2), score public.d_positive, tail text);
INSERT INTO public.d_twin_native VALUES (1, '{"b": [1, 2], "a": 1}', 1.005, 5, 'x'), (2, NULL, 99.994, 7, NULL);
DO $$
DECLARE actual jsonb; expected jsonb;
BEGIN
  SELECT jsonb_agg(to_jsonb(t) ORDER BY id) INTO actual FROM public.d_twin AS t;
  SELECT jsonb_agg(to_jsonb(t) ORDER BY id) INTO expected FROM public.d_twin_native AS t;
  IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION 'foreign rows % differ from native rows %', actual, expected; END IF;
END
$$;
DROP FOREIGN TABLE public.d_twin;
DROP TABLE public.d_twin_native;
DROP FUNCTION data_proxy.d_twin(jsonb);
\echo ok - text for jsonb, a numeric typmod, a domain and a middle dropped column equal the native table

-- ==== Check: a long scan keeps its memory bounded ==============================
-- The scan converts one row at a time in a context that it resets. A plain row allocates nothing in that context, and an
-- aggregate row allocates its datum arrays and its tuple there. An aggregate scan of 400000 groups leaks about 40 MB
-- without the reset. The peak memory of the backend must grow by less than 25 MB.
CREATE FUNCTION data_proxy.d_groups_rows(jsonb) RETURNS TABLE(id bigint) LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog AS 'SELECT 1::bigint';
CREATE FUNCTION data_proxy.d_groups(jsonb) RETURNS TABLE(result text[]) LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog AS $q$SELECT ARRAY[g::text, '1'] FROM generate_series(1, 400000) g$q$;
CREATE FOREIGN TABLE public.d_groups(id bigint) SERVER pg_data_proxy_test
OPTIONS (read_function 'data_proxy.d_groups_rows', aggregate_function 'data_proxy.d_groups', aggregation 'true');
CREATE FUNCTION data_proxy.peak_kb() RETURNS bigint LANGUAGE sql AS
$f$SELECT substring(pg_read_file('/proc/self/status') FROM 'VmHWM:\s+([0-9]+) kB')::bigint$f$;
CREATE FUNCTION data_proxy.walk_groups() RETURNS bigint LANGUAGE plpgsql AS $$
DECLARE seen bigint := 0; item record;
BEGIN
  FOR item IN SELECT id, count(*) AS n FROM public.d_groups GROUP BY id LOOP seen := seen + 1; END LOOP;
  RETURN seen;
END
$$;
DO $$
DECLARE before_kb bigint := data_proxy.peak_kb(); groups bigint := data_proxy.walk_groups();
BEGIN
  IF groups <> 400000 THEN RAISE EXCEPTION 'a long aggregate scan returned % groups', groups; END IF;
  IF data_proxy.peak_kb() - before_kb > 25000 THEN
    RAISE EXCEPTION 'a long aggregate scan raised the peak memory by % kB', data_proxy.peak_kb() - before_kb;
  END IF;
END
$$;
DROP FUNCTION data_proxy.walk_groups();
DROP FUNCTION data_proxy.peak_kb();
DROP FOREIGN TABLE public.d_groups;
DROP FUNCTION data_proxy.d_groups(jsonb), data_proxy.d_groups_rows(jsonb);
\echo ok - an aggregate scan of 400000 groups keeps the peak memory of the backend within 25 MB

-- ==== Check: a replaced reader ================================================
-- A prepared statement must see a reader that is dropped and recreated with another type.
PREPARE d_replaced_scan AS SELECT count(*) FROM public.d_replaced;
EXECUTE d_replaced_scan;
DROP FUNCTION data_proxy.d_replaced(jsonb);
SELECT data_proxy.test_reader('d_replaced', 'id text', $$SELECT '1'::text$$);
DO $$
BEGIN
  PERFORM data_proxy.test_expect('EXECUTE d_replaced_scan', '42804', '%reader column 1 "id"%foreign table column "id"%');
END
$$;
\echo ok - a prepared scan fails with 42804 after its reader changes type
DEALLOCATE d_replaced_scan;

-- ==== Check: a conversion error equals the native error ======================
-- PostgreSQL converts the rows inside a generated statement, so a value that its foreign column refuses raises the same
-- SQLSTATE and message as an INSERT into a native table. The error has no context line for the column, because the
-- generated statement converts the whole row at once. The test checks the state and the message against the native
-- table, for the first row and for a later row.
SELECT data_proxy.test_reader('d_context_numeric', 'id bigint, amount numeric', 'SELECT 1::bigint, 1234.5::numeric');
CREATE FOREIGN TABLE public.d_context_numeric(id bigint, amount numeric(5,2))
SERVER pg_data_proxy_test OPTIONS (read_function 'data_proxy.d_context_numeric');
SELECT data_proxy.test_reader('d_context_varchar', 'id bigint, label varchar', $$SELECT 1::bigint, 'abcd'::varchar$$);
CREATE FOREIGN TABLE public.d_context_varchar(id bigint, label varchar(3))
SERVER pg_data_proxy_test OPTIONS (read_function 'data_proxy.d_context_varchar');
SELECT data_proxy.test_reader('d_context_second', 'id bigint, amount numeric', 'SELECT 1::bigint, 1.5::numeric UNION ALL SELECT 2, 99999.5');
CREATE FOREIGN TABLE public.d_context_second(id bigint, amount numeric(4,1))
SERVER pg_data_proxy_test OPTIONS (read_function 'data_proxy.d_context_second');
CREATE TABLE public.d_native_numeric(id bigint, amount numeric(5,2));
CREATE TABLE public.d_native_varchar(id bigint, label varchar(3));
CREATE TABLE public.d_native_second(id bigint, amount numeric(4,1));
CREATE FUNCTION data_proxy.test_failure(command text) RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
  EXECUTE command;
  RAISE EXCEPTION 'command did not fail: %', command;
EXCEPTION WHEN OTHERS THEN
  IF SQLERRM LIKE 'command did not fail%' THEN RAISE; END IF;
  RETURN SQLSTATE || ' ' || SQLERRM;
END
$$;
DO $$
DECLARE pair text[];
BEGIN
  FOREACH pair SLICE 1 IN ARRAY ARRAY[
    ARRAY['d_context_numeric', 'd_native_numeric', 'VALUES (1::bigint, 1234.5::numeric)'],
    ARRAY['d_context_varchar', 'd_native_varchar', $q$VALUES (1::bigint, 'abcd'::varchar)$q$],
    ARRAY['d_context_second', 'd_native_second', 'VALUES (1::bigint, 1.5::numeric), (2, 99999.5)']] LOOP
    IF data_proxy.test_failure(format('SELECT * FROM public.%I', pair[1])) IS DISTINCT FROM
       data_proxy.test_failure(format('INSERT INTO public.%I %s', pair[2], pair[3])) THEN
      RAISE EXCEPTION 'foreign error differs from native error for %: % versus %', pair[1],
        data_proxy.test_failure(format('SELECT * FROM public.%I', pair[1])),
        data_proxy.test_failure(format('INSERT INTO public.%I %s', pair[2], pair[3]));
    END IF;
  END LOOP;
  -- A scan with no error still works in the same session.
  IF (SELECT count(*) FROM public.d_valid) <> 2 THEN RAISE EXCEPTION 'a valid scan failed after a conversion error'; END IF;
END
$$;
DROP FOREIGN TABLE public.d_context_numeric, public.d_context_varchar, public.d_context_second;
DROP TABLE public.d_native_numeric, public.d_native_varchar, public.d_native_second;
DROP FUNCTION data_proxy.d_context_numeric(jsonb), data_proxy.d_context_varchar(jsonb), data_proxy.d_context_second(jsonb);
DROP FUNCTION data_proxy.test_failure(text);
\echo ok - a conversion error equals the native table error in state and message, and has no column context line

-- ==== Check: ALTER FOREIGN TABLE after a cached plan ==========================
-- A generic plan that is already cached must not run against the old shape. A type change in a column that the plan
-- does not read must not break the plan, and a type change in a column that the reader still returns as the old type
-- must raise 42804 and name the column. Dropping the column that a cached plan reads must raise 42703.
SELECT data_proxy.test_reader('d_altered', 'id bigint, amount numeric, label text',
  $$SELECT * FROM (VALUES (1::bigint, 1.5::numeric, 'a'::text), (2, 2.5, 'b')) AS v$$);
CREATE FOREIGN TABLE public.d_altered(id bigint, amount numeric, label text)
SERVER pg_data_proxy_test OPTIONS (read_function 'data_proxy.d_altered');
SET plan_cache_mode = force_generic_plan;
PREPARE d_altered_ids AS SELECT id FROM public.d_altered WHERE id > 1;
PREPARE d_altered_label AS SELECT id, label FROM public.d_altered;
EXECUTE d_altered_ids;
EXECUTE d_altered_label;
DO $$
DECLARE found bigint;
BEGIN
  EXECUTE 'SELECT count(*) FROM (SELECT id FROM public.d_altered WHERE id > 1) r' INTO found;
  IF found <> 1 THEN RAISE EXCEPTION 'the scan changed before the ALTER'; END IF;
END
$$;
ALTER FOREIGN TABLE public.d_altered ALTER COLUMN amount TYPE text;
SELECT data_proxy.test_expect('EXECUTE d_altered_ids', '42804', '%reader column 2 "amount"%foreign table column "amount"%');
SELECT data_proxy.test_expect('SELECT id FROM public.d_altered', '42804', '%reader column 2 "amount"%foreign table column "amount"%');
ALTER FOREIGN TABLE public.d_altered ALTER COLUMN amount TYPE numeric;
EXECUTE d_altered_ids;
DO $$
DECLARE found bigint;
BEGIN
  EXECUTE 'SELECT count(*) FROM (SELECT id FROM public.d_altered WHERE id > 1) r' INTO found;
  IF found <> 1 THEN RAISE EXCEPTION 'the scan did not recover after the type returned'; END IF;
END
$$;
ALTER FOREIGN TABLE public.d_altered DROP COLUMN label;
SELECT data_proxy.test_expect('EXECUTE d_altered_label', '42703', '%label%');
RESET plan_cache_mode;
DEALLOCATE d_altered_ids;
DEALLOCATE d_altered_label;
DROP FOREIGN TABLE public.d_altered;
DROP FUNCTION data_proxy.d_altered(jsonb);
\echo ok - ALTER FOREIGN TABLE after a cached plan raises 42804 for a changed column type and 42703 for a dropped column, and the plan recovers

-- ==== Cleanup =================================================================

DROP FOREIGN TABLE public.d_valid, public.d_overflow, public.d_dropped, public.d_collate,
  public.d_swapped, public.d_retyped, public.d_empty, public.d_renamed, public.d_integer,
  public.d_text_numeric, public.d_replaced;
DROP FUNCTION data_proxy.d_valid(jsonb), data_proxy.d_overflow(jsonb), data_proxy.d_dropped(jsonb),
  data_proxy.d_collate(jsonb), data_proxy.d_swapped(jsonb), data_proxy.d_retyped(jsonb),
  data_proxy.d_empty(jsonb), data_proxy.d_renamed(jsonb), data_proxy.d_integer(jsonb),
  data_proxy.d_text_numeric(jsonb), data_proxy.d_replaced(jsonb);
DROP FOREIGN TABLE public.d_copy, public.d_domain, public.d_varchar, public.d_stamp;
DROP FUNCTION data_proxy.d_copy(jsonb), data_proxy.d_domain(jsonb), data_proxy.d_varchar(jsonb), data_proxy.d_stamp(jsonb);
DROP TABLE public.d_toast_source;
DROP DOMAIN public.d_positive;
DROP TYPE public.d_mood;
DROP FUNCTION data_proxy.test_reader(text, text, text);
DROP FUNCTION data_proxy.test_expect(text, text, text);
DROP SERVER pg_data_proxy_test;
DROP EXTENSION pg_data_proxy;
\o
SELECT 'pg_data_proxy descriptors passed';
