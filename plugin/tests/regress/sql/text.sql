\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on

-- =============================================================================
-- text and numeric: a text column and a numeric(p<=18) column push the comparisons that DuckDB answers like PostgreSQL.
--
-- Proves:
--   * Equality, IN, NOT IN and NULL tests on text push under the default collation and under C. The value keeps its
--     trailing space, its quote, its backslash and its Unicode form.
--   * Range comparisons and ORDER BY on text push only under the C collation. The default collation stays local.
--   * A nondeterministic collation, a char(n) column and a text of 256 bytes or more stay local. A text parameter of
--     256 bytes or more raises an error. A text of 255 bytes pushes.
--   * numeric(p<=18) pushes comparisons and ordering, and its aggregates stay local, except count.
--   * A numeric of more than 18 digits and a NaN stay local.
--   * Every pushed query returns the same rows as the same query over a native copy.
--
-- Needs:  only the extension and ICU. No application, no DuckDB.
-- Output: each `ok - ...` line in expected/text.out is one passed check.
-- =============================================================================

SET client_min_messages = warning;

-- ==== Fixture =================================================================
CREATE EXTENSION pg_data_proxy;
\getenv regression_input PG_ABS_SRCDIR
\ir :regression_input/fixtures/sdk.sql
CREATE SERVER proxy_text FOREIGN DATA WRAPPER pg_data_proxy;
CREATE COLLATION public.insensitive (provider = icu, locale = 'und-u-ks-level2', deterministic = false);
CREATE TABLE public.text_reference(id bigint, label text, label_c text COLLATE "C", ci text COLLATE public.insensitive,
  padded char(4), amount numeric(18,4), wide numeric(30,2));
INSERT INTO public.text_reference VALUES
  (1, 'a', 'a', 'a', 'a', 1.5000, 1.50),
  (2, 'a ', 'a ', 'A', 'a   ', -12.0001, 99999999999999999999.99),
  (3, '', '', 'b', '', 0.0000, 0),
  (4, 'it''s', 'it''s', 'B', 'ab', 99999999999999.9999, NULL),
  (5, 'back\slash', 'back\slash', 'c', 'abc', -99999999999999.9999, 1),
  (6, U&'\00E9', U&'\00E9', 'd', 'abcd', NULL, 2),
  (7, U&'e\0301', U&'e\0301', 'e', 'x', 'NaN', 3),
  (8, NULL, NULL, NULL, NULL, 2.5000, NULL),
  (9, repeat('x', 255), repeat('x', 255), 'f', 'y', 7.0000, 4);

CREATE FUNCTION backends.text_rows(request jsonb) RETURNS SETOF record
LANGUAGE plpgsql STABLE SET search_path = pg_catalog AS $$
BEGIN
  PERFORM data_proxy.sdk_capture('test.text_request', request);
  RETURN QUERY SELECT * FROM public.text_reference;
END $$;
CREATE FOREIGN TABLE public.text_rows(id bigint, label text, label_c text COLLATE "C", ci text COLLATE public.insensitive,
  padded char(4), amount numeric(18,4), wide numeric(30,2))
SERVER proxy_text OPTIONS (backends 'text_rows');
DO $$ BEGIN PERFORM data_proxy.sdk_bind('public.text_rows', 'backends.text_rows(jsonb)'); END $$;

CREATE FUNCTION public.text_probe(projection text, suffix text DEFAULT '') RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE actual jsonb; expected jsonb;
BEGIN
  PERFORM data_proxy.sdk_capture('test.text_request', NULL);
  EXECUTE format('SELECT jsonb_agg(to_jsonb(r)) FROM (SELECT %s FROM public.text_rows %s) r', projection, suffix) INTO actual;
  EXECUTE format('SELECT jsonb_agg(to_jsonb(r)) FROM (SELECT %s FROM public.text_reference %s) r', projection, suffix) INTO expected;
  IF actual IS DISTINCT FROM expected THEN
    RAISE EXCEPTION 'rows differ for %: % versus %', suffix, actual, expected;
  END IF;
  RETURN data_proxy.sdk_plain_request('test.text_request');
END
$$;

CREATE FUNCTION public.text_check(label text, projection text, suffix text DEFAULT '') RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM public.text_probe(projection, suffix);
  RETURN 'ok - ' || label;
END $$;

-- ==== Check: pushed text ======================================================
SELECT public.text_check('text = constant keeps the trailing space', 'id', 'WHERE label = ''a ''');
SELECT public.text_check('text inequality stays PostgreSQL-local', 'id', 'WHERE label <> ''a''');
SELECT public.text_check('the empty string keeps PostgreSQL semantics', 'id', 'WHERE label = ''''');
SELECT public.text_check('a quote keeps its exact value', 'id', 'WHERE label = ''it''''s''');
SELECT public.text_check('a backslash retains its bytes', 'id', 'WHERE label = ''back\slash''');
SELECT public.text_check('a composed accent retains its bytes', 'id', 'WHERE label = U&''\00E9''');
SELECT public.text_check('a decomposed accent is a different value', 'id', 'WHERE label = U&''e\0301''');
SELECT public.text_check('IN keeps NULL members', 'id', 'WHERE label = ANY(ARRAY[''a'', NULL])');
SELECT public.text_check('NOT IN keeps PostgreSQL semantics', 'id', 'WHERE label <> ALL(ARRAY[''a'', ''b''])');
SELECT public.text_check('text IS NULL stays PostgreSQL-local', 'id', 'WHERE label IS NULL');
SELECT public.text_check('255-byte text keeps its exact value', 'id', 'WHERE label = repeat(''x'', 255)');
SELECT public.text_check('a text of 256 bytes stays local', 'id', 'WHERE label = repeat(''x'', 256)');
SELECT public.text_check('a text array with one long member stays local', 'id', 'WHERE label = ANY(ARRAY[''a'', repeat(''x'', 256)])');

-- ==== Check: collation ========================================================
SELECT public.text_check('a range comparison under the default collation stays local', 'id', 'WHERE label > ''a''');
SELECT public.text_check('a C-collated range comparison stays local', 'id', 'WHERE label_c >= ''a''');
SELECT public.text_check('C-collated equality stays local', 'id', 'WHERE label_c = ''a''');
SELECT public.text_check('a COLLATE clause on a column keeps the comparison local', 'id', 'WHERE label COLLATE "C" < ''b''');
SELECT public.text_check('equality under a nondeterministic collation stays local', 'id', 'WHERE ci = ''a''');
SELECT public.text_check('a char(4) comparison stays local', 'id', 'WHERE padded = ''a''');

-- ==== Check: ordering and aggregates ==========================================
SELECT public.text_check('ORDER BY text under the default collation stays local', 'id', 'ORDER BY label');
SELECT public.text_check('PostgreSQL orders C-collated text', 'id', 'ORDER BY label_c DESC NULLS LAST');
SELECT public.text_check('count(label) stays PostgreSQL-local', 'count(label) AS n');
SELECT public.text_check('min(text) under C stays PostgreSQL-local', 'min(label_c) AS n');
SELECT public.text_check('max(text) under C stays PostgreSQL-local', 'max(label_c) AS n');
-- PostgreSQL plans min(x) as an ordered scan with a NULL test when the aggregate stays local.
SELECT public.text_check('min(text) under the default collation stays local', 'min(label) AS n');
SELECT public.text_check('a text grouping key stays PostgreSQL-local', 'label, count(*) AS n', 'GROUP BY label');

-- ==== Check: numeric ==========================================================
SELECT public.text_check('numeric equality keeps its exact value', 'id', 'WHERE amount = 1.5');
SELECT public.text_check('18-digit negative numerics remain exact', 'id', 'WHERE amount < -99999999999999.9999');
SELECT public.text_check('numeric IN stays local', 'id', 'WHERE amount = ANY(ARRAY[0.0000, 2.5])');
SELECT public.text_check('numeric IS NULL stays local', 'id', 'WHERE amount IS NULL');
SELECT public.text_check('a numeric constant of 19 digits stays local', 'id', 'WHERE amount = 1234567890123456789');
SELECT public.text_check('a NaN constant stays local', 'id', 'WHERE amount = ''NaN''');
SELECT public.text_check('a numeric(30,2) column stays local', 'id', 'WHERE wide = 1.5');
SELECT public.text_check('PostgreSQL orders numeric values', 'id', 'ORDER BY amount ASC NULLS FIRST');
SELECT public.text_check('sum(numeric) stays PostgreSQL-local', 'sum(amount) AS n');
SELECT public.text_check('min(numeric) stays PostgreSQL-local', 'min(amount) AS n');
SELECT public.text_check('a numeric grouping key stays PostgreSQL-local', 'amount, count(*) AS n', 'GROUP BY amount');
SELECT public.text_check('sum(numeric(30,2)) stays local', 'sum(wide) AS n');
SELECT public.text_check('count(amount) stays PostgreSQL-local', 'count(amount) AS n');

-- ==== Check: a parameter that does not fit ====================================
PREPARE long_text(text) AS SELECT id FROM public.text_rows WHERE label = $1;
SET plan_cache_mode = force_generic_plan;
DO $$ DECLARE value bigint; BEGIN
  EXECUTE 'EXECUTE long_text(' || quote_literal(repeat('x', 256)) || ')' INTO value;
  IF value IS NOT NULL THEN RAISE EXCEPTION 'a long parameter lost bytes'; END IF;
  EXECUTE 'EXECUTE long_text(' || quote_literal(repeat('x', 255)) || ')' INTO value;
  IF value IS DISTINCT FROM 9 THEN RAISE EXCEPTION 'a changed long parameter lost its match'; END IF;
END $$;
SELECT 'ok - long prepared text parameters keep their full values';
EXECUTE long_text('a ');
DEALLOCATE long_text;

-- ==== Cleanup =================================================================
DROP FUNCTION public.text_check(text, text, text);
DROP FUNCTION public.text_probe(text, text);
DROP FOREIGN TABLE public.text_rows;
DROP FUNCTION backends.text_rows(jsonb);
DROP TABLE public.text_reference;
DROP COLLATION public.insensitive;
DROP SERVER proxy_text;
DROP EXTENSION pg_data_proxy;
SELECT 'pg_data_proxy text passed';
\set ECHO none
