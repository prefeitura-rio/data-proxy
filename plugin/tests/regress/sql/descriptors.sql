\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages = warning;
CREATE EXTENSION pg_data_proxy;
\getenv regression_input PG_ABS_SRCDIR
\ir :regression_input/fixtures/sdk.sql
CREATE SERVER pg_data_proxy_test FOREIGN DATA WRAPPER pg_data_proxy;
CREATE FUNCTION data_proxy.test_expect(command text, expected text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  BEGIN EXECUTE command;
  EXCEPTION WHEN OTHERS THEN IF SQLSTATE = expected THEN RETURN; END IF; RAISE; END;
  RAISE EXCEPTION 'command did not fail: %', command;
END $$;
CREATE FUNCTION backends.d_valid(jsonb) RETURNS SETOF record LANGUAGE sql STABLE AS $$
  SELECT 1::bigint, 'a'::text, 1.239::numeric(5,2), '{"k":[1]}'::jsonb
  UNION ALL SELECT 2::bigint, NULL::text, NULL::numeric(5,2), NULL::jsonb
$$;
CREATE FOREIGN TABLE public.d_valid(id bigint, label text, amount numeric(5,2), body jsonb)
SERVER pg_data_proxy_test OPTIONS (backends 'd_valid');
DO $$ BEGIN PERFORM data_proxy.sdk_bind('public.d_valid', 'backends.d_valid(jsonb)'); END $$;
DO $$ DECLARE actual jsonb; BEGIN
  SELECT jsonb_agg(to_jsonb(r) ORDER BY id) INTO actual FROM public.d_valid r;
  IF actual <> '[{"id":1,"label":"a","amount":1.24,"body":{"k":[1]}},{"id":2,"label":null,"amount":null,"body":null}]'::jsonb THEN
    RAISE EXCEPTION 'native typed rows changed: %', actual;
  END IF;
END $$;
\echo ok - SQL backends preserve native numeric typmods, JSONB and NULL values

CREATE FUNCTION backends.d_text(jsonb) RETURNS SETOF record LANGUAGE sql STABLE AS $$ SELECT '1'::text $$;
CREATE FUNCTION backends.d_empty(jsonb) RETURNS SETOF record LANGUAGE sql STABLE AS $$ SELECT NULL::text WHERE false $$;
CREATE FUNCTION backends.d_integer(jsonb) RETURNS SETOF record LANGUAGE sql STABLE AS $$ SELECT 1::integer $$;
CREATE FOREIGN TABLE public.d_text(id bigint) SERVER pg_data_proxy_test OPTIONS (backends 'd_text');
CREATE FOREIGN TABLE public.d_empty(id bigint) SERVER pg_data_proxy_test OPTIONS (backends 'd_empty');
CREATE FOREIGN TABLE public.d_integer(id bigint) SERVER pg_data_proxy_test OPTIONS (backends 'd_integer');
DO $$ BEGIN
  PERFORM data_proxy.sdk_bind('public.d_text', 'backends.d_text(jsonb)');
  PERFORM data_proxy.sdk_bind('public.d_empty', 'backends.d_empty(jsonb)');
  PERFORM data_proxy.sdk_bind('public.d_integer', 'backends.d_integer(jsonb)');
  PERFORM data_proxy.test_expect('SELECT * FROM public.d_text', '42P13');
  PERFORM data_proxy.test_expect('SELECT * FROM public.d_empty', '42P13');
  IF (SELECT id FROM public.d_integer) <> 1 THEN RAISE EXCEPTION 'native integer widening changed the value'; END IF;
END $$;
\echo ok - retyped and empty records fail while exact native integer widening succeeds

CREATE TABLE public.d_toast_source(id bigint, big text);
ALTER TABLE public.d_toast_source ALTER COLUMN big SET STORAGE EXTERNAL;
INSERT INTO public.d_toast_source SELECT 1, string_agg(md5(g::text), '') FROM generate_series(1,9000) g;
CREATE DOMAIN public.d_positive AS bigint NOT NULL CHECK (VALUE > 0);
CREATE TYPE public.d_mood AS ENUM ('sad','ok');
CREATE TABLE public.d_reference(id bigint, flag boolean, label text, big text, ext text, amount numeric, day date, stamp timestamp,
  zoned timestamptz, ratio float8, small float4, tag uuid, raw bytea, span interval, words text[], mood public.d_mood, payload jsonb);
INSERT INTO public.d_reference SELECT * FROM (VALUES
    (1::bigint, true, 'plain'::text, (SELECT string_agg(md5(g::text), '') FROM generate_series(1, 7000) g), (SELECT big FROM public.d_toast_source),
      123456789012345678901234567890.123456789::numeric, date '2026-03-08', timestamp '2026-03-08 01:02:03.456789',
      timestamptz '2026-03-08 02:30:00+00', 0.1::float8 + 0.2::float8, 0.1::float4,
      '00000000-0000-0000-0000-00000000000a'::uuid, '\x00ff10'::bytea, interval '1 mon 2 days 3 hours', ARRAY['a', NULL, 'b,c'], 'ok'::public.d_mood,
      '{"a": [1, 2, {"b": null}], "u": "á😀"}'::jsonb),
    (2::bigint, false, ''::text, ''::text, ''::text,
      'NaN'::numeric, date 'infinity', timestamp '-infinity', timestamptz 'infinity',
      '-0'::float8, 'NaN'::float4, NULL::uuid, ''::bytea, interval '-1 day', ARRAY[]::text[], 'sad'::public.d_mood, '[]'::jsonb),
    (3::bigint, NULL::boolean, NULL::text, NULL::text, NULL::text, NULL::numeric, NULL::date, NULL::timestamp, NULL::timestamptz,
      NULL::float8, NULL::float4, NULL::uuid, NULL::bytea, NULL::interval, NULL::text[], NULL::public.d_mood, NULL::jsonb),
    (9223372036854775807::bigint, true, 'á😀'::text, 'x'::text, 'y'::text, -0.0000001::numeric, date '4713-01-01 BC',
      timestamp '294276-12-31 23:59:59.999999', timestamptz '4713-01-01 00:00:00+00 BC',
      'Infinity'::float8, '-Infinity'::float4, 'ffffffff-ffff-ffff-ffff-ffffffffffff'::uuid, '\xdeadbeef'::bytea,
      interval '178000000 years', ARRAY['x'], 'ok'::public.d_mood, '{}'::jsonb)) AS v;
CREATE FUNCTION backends.d_copy(jsonb) RETURNS SETOF record LANGUAGE sql STABLE AS $$ SELECT * FROM public.d_reference $$;
CREATE FOREIGN TABLE public.d_copy(id bigint, flag boolean, label text, big text, ext text, amount numeric, day date, stamp timestamp,
  zoned timestamptz, ratio float8, small float4, tag uuid, raw bytea, span interval, words text[], mood public.d_mood, payload jsonb)
SERVER pg_data_proxy_test OPTIONS (backends 'd_copy');
DO $$ BEGIN
  PERFORM data_proxy.sdk_bind('public.d_copy', 'backends.d_copy(jsonb)');
  IF EXISTS (SELECT * FROM public.d_copy EXCEPT ALL SELECT * FROM public.d_reference)
    OR EXISTS (SELECT * FROM public.d_reference EXCEPT ALL SELECT * FROM public.d_copy) THEN
    RAISE EXCEPTION 'native backend lost typed edge values';
  END IF;
END $$;
\echo ok - 17 native types preserve TOAST, NaN, infinity, BC, wide years, arrays, enums and JSONB

CREATE FUNCTION backends.d_domain(jsonb) RETURNS SETOF record LANGUAGE sql STABLE AS $$ SELECT 5::public.d_positive $$;
CREATE FOREIGN TABLE public.d_domain(id public.d_positive) SERVER pg_data_proxy_test OPTIONS (backends 'd_domain');
DO $$ BEGIN
  PERFORM data_proxy.sdk_bind('public.d_domain', 'backends.d_domain(jsonb)');
  IF (SELECT id FROM public.d_domain) <> 5 THEN RAISE EXCEPTION 'domain value changed'; END IF;
END $$;
CREATE FUNCTION backends.d_overflow(jsonb) RETURNS SETOF record LANGUAGE plpgsql STABLE AS $$
DECLARE value numeric := 1234.5;
BEGIN RETURN QUERY SELECT value::numeric(5,2); END $$;
CREATE FOREIGN TABLE public.d_overflow(amount numeric(5,2)) SERVER pg_data_proxy_test OPTIONS (backends 'd_overflow');
DO $$ BEGIN
  PERFORM data_proxy.sdk_bind('public.d_overflow', 'backends.d_overflow(jsonb)');
  PERFORM data_proxy.test_expect('SELECT * FROM public.d_overflow', '22003');
END $$;
CREATE FUNCTION backends.d_constraints(jsonb) RETURNS SETOF record LANGUAGE plpgsql STABLE AS $$
DECLARE value bigint := -1;
BEGIN RETURN QUERY SELECT value::public.d_positive; END $$;
CREATE FOREIGN TABLE public.d_constraints(id public.d_positive) SERVER pg_data_proxy_test OPTIONS (backends 'd_constraints');
DO $$ BEGIN
  PERFORM data_proxy.sdk_bind('public.d_constraints', 'backends.d_constraints(jsonb)');
  PERFORM data_proxy.test_expect('SELECT * FROM public.d_constraints', '23514');
END $$;
\echo ok - domains and native numeric overflow keep PostgreSQL constraint errors

PREPARE changed_backend AS SELECT id FROM public.d_domain;
EXECUTE changed_backend;
DROP FUNCTION backends.d_domain(jsonb);
CREATE FUNCTION backends.d_domain(jsonb) RETURNS SETOF record LANGUAGE sql STABLE AS $$ SELECT 'wrong'::text $$;
DO $$ BEGIN
  PERFORM data_proxy.test_expect('EXECUTE changed_backend', '55000');
  PERFORM data_proxy.sdk_bind('public.d_domain', 'backends.d_domain(jsonb)');
  PERFORM data_proxy.test_expect('EXECUTE changed_backend', '42P13');
END $$;
DEALLOCATE changed_backend;
\echo ok - generic plans recheck handler identity and reject incompatible re-registration

DROP FOREIGN TABLE public.d_valid, public.d_text, public.d_empty, public.d_integer, public.d_copy, public.d_domain, public.d_overflow, public.d_constraints;
DROP FUNCTION backends.d_valid(jsonb), backends.d_text(jsonb), backends.d_empty(jsonb), backends.d_integer(jsonb), backends.d_copy(jsonb), backends.d_domain(jsonb), backends.d_overflow(jsonb), backends.d_constraints(jsonb);
DROP TABLE public.d_reference, public.d_toast_source;
DROP DOMAIN public.d_positive;
DROP TYPE public.d_mood;
DROP FUNCTION data_proxy.test_expect(text, text);
DROP SERVER pg_data_proxy_test;
DROP EXTENSION pg_data_proxy;
\o
SELECT 'pg_data_proxy descriptors passed';
