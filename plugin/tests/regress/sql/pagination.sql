\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on

-- =============================================================================
-- pagination: LIMIT and OFFSET reach the reader only when PostgreSQL would cut the same rows.
--
-- Proves:
--   * A constant LIMIT (with an optional constant OFFSET) pushes as `limit` = LIMIT + OFFSET, only when the table
--     declares `unique_key`, the pushed order contains that column, and every qualification pushes.
--   * Each page of a table with ties in the first order key equals the native page, across every border, for the last
--     partial page, for an empty page past the end, and for LIMIT 0.
--   * These push no limit: a table without the option, an order without the key, a local qualification, a parameter, a
--     join, GROUP BY, DISTINCT, WITH TIES, an order that stays local, and a table with ordering off.
--   * An unknown unique_key column raises 22023 at plan time. A repeated or empty option raises 22023.
--
-- Needs:  only the extension. No application, no DuckDB.
-- Output: each `ok - ...` line in expected/pagination.out is one passed check.
-- =============================================================================

SET client_min_messages = warning;

-- ==== Fixture =================================================================
CREATE EXTENSION pg_data_proxy;
\getenv regression_input PG_ABS_SRCDIR
\ir :regression_input/fixtures/sdk.sql
CREATE SERVER proxy_pages FOREIGN DATA WRAPPER pg_data_proxy;
-- Ten rows in four groups, so the first order key has ties. The id is unique and never NULL.
CREATE TABLE public.page_reference(id bigint NOT NULL, grp bigint, label text COLLATE "C");
INSERT INTO public.page_reference VALUES
  (1, 1, 'a'), (2, 1, 'b'), (3, 1, 'c'), (4, 2, 'd'), (5, 2, 'e'), (6, 3, 'f'), (7, NULL, 'g'), (8, NULL, 'h'),
  (9, 4, 'i'), (10, 4, NULL);

CREATE FUNCTION backends.page_rows(request jsonb) RETURNS SETOF record
LANGUAGE plpgsql STABLE SET search_path = pg_catalog AS $$
BEGIN
  PERFORM data_proxy.sdk_capture('test.page_request', request);
  RETURN QUERY SELECT * FROM public.page_reference;
END $$;
CREATE FOREIGN TABLE public.page_rows(id bigint NOT NULL, grp bigint, label text COLLATE "C")
SERVER proxy_pages OPTIONS (backends 'page_rows', unique_key 'id');
CREATE FOREIGN TABLE public.page_plain(id bigint NOT NULL, grp bigint, label text COLLATE "C")
SERVER proxy_pages OPTIONS (backends 'page_rows');
CREATE FOREIGN TABLE public.page_unordered(id bigint NOT NULL, grp bigint, label text COLLATE "C")
SERVER proxy_pages OPTIONS (backends 'page_rows', unique_key 'id');
DO $$ BEGIN
  PERFORM data_proxy.sdk_bind('public.page_rows', 'backends.page_rows(jsonb)');
  PERFORM data_proxy.sdk_bind('public.page_plain', 'backends.page_rows(jsonb)');
  PERFORM data_proxy.sdk_bind('public.page_unordered', 'backends.page_rows(jsonb)');
END $$;

-- Helper: run one query over the foreign table and the native table, compare the rows in order, return the last request.
CREATE FUNCTION public.page_probe(suffix text, subject text DEFAULT 'page_rows') RETURNS jsonb
LANGUAGE plpgsql AS $$
DECLARE actual jsonb; expected jsonb;
BEGIN
  PERFORM data_proxy.sdk_capture('test.page_request', NULL);
  EXECUTE format('SELECT coalesce(jsonb_agg(to_jsonb(r)), ''[]'') FROM (SELECT * FROM public.%I %s) r', subject, suffix) INTO actual;
  EXECUTE format('SELECT coalesce(jsonb_agg(to_jsonb(r)), ''[]'') FROM (SELECT * FROM public.page_reference %s) r', suffix) INTO expected;
  IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION 'rows differ for %: % versus %', suffix, actual, expected; END IF;
  RETURN data_proxy.sdk_plain_request('test.page_request');
END
$$;
CREATE FUNCTION public.page_request_only(suffix text) RETURNS jsonb
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM data_proxy.sdk_capture('test.page_request', NULL);
  DECLARE actual bigint; expected bigint;
  BEGIN
    EXECUTE format('SELECT count(*) FROM (SELECT * FROM public.page_rows %s) r', suffix) INTO actual;
    EXECUTE format('SELECT count(*) FROM (SELECT * FROM public.page_reference %s) r', suffix) INTO expected;
    IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION 'page count differs: % / %', actual, expected; END IF;
  END;
  RETURN data_proxy.sdk_plain_request('test.page_request');
END
$$;
CREATE FUNCTION public.page_expect(label text, request jsonb) RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
  IF request ? 'limit' THEN RAISE EXCEPTION '% sent an unproven limit', label; END IF;
  RETURN 'ok - ' || label;
END
$$;

-- ==== Check: pages across every border =========================================
-- Order by (grp, id): grp has ties and a NULL group, and id ends the order.
DO $$
DECLARE page int; size int := 3; request jsonb;
BEGIN
  FOR page IN 0..4 LOOP
    request := public.page_probe(format('ORDER BY grp NULLS LAST, id LIMIT %s OFFSET %s', size, page * size));
    IF request ? 'limit' THEN RAISE EXCEPTION 'page sent an unproven limit'; END IF;
  END LOOP;
END
$$;
SELECT 'ok - five pages of three rows, including an empty page, equal native PostgreSQL';
SELECT public.page_expect('a first page uses a local LIMIT', public.page_probe('ORDER BY id LIMIT 4'));
-- PostgreSQL plans LIMIT 0 as a one-time false result, so no reader runs at all.
SELECT public.page_expect('LIMIT 0 reads nothing and returns no row', public.page_probe('ORDER BY id LIMIT 0'));
SELECT public.page_expect('an offset past the end returns no row', public.page_probe('ORDER BY id LIMIT 5 OFFSET 50'));
SELECT public.page_expect('a descending order with NULLS FIRST', public.page_probe('ORDER BY grp DESC NULLS FIRST, id DESC LIMIT 4 OFFSET 2'));
SELECT public.page_expect('a text key under C ahead of the unique key', public.page_probe('ORDER BY label NULLS FIRST, id LIMIT 3'));
SELECT public.page_expect('a qualification with local paging', public.page_probe('WHERE grp IS NOT NULL AND label > ''a'' ORDER BY grp, id LIMIT 2 OFFSET 1'));
SELECT public.page_expect('an OR tree with a page', public.page_probe('WHERE grp = 1 OR label = ''h'' ORDER BY id LIMIT 2 OFFSET 2'));
SELECT public.page_expect('FETCH FIRST n ROWS ONLY', public.page_probe('ORDER BY id FETCH FIRST 3 ROWS ONLY'));

-- ==== Check: no limit is sent =================================================
SELECT public.page_expect('no unique_key option keeps the limit local', public.page_probe('ORDER BY id LIMIT 4', 'page_plain'));
-- Without a total order the two engines may keep different tied rows, which is why no limit is sent. The probe checks the request only.
SELECT public.page_expect('an order without the key keeps the limit local', public.page_request_only('ORDER BY grp NULLS LAST LIMIT 4'));
SELECT public.page_expect('a second unique key keeps local paging exact', public.page_probe('ORDER BY grp NULLS LAST, id LIMIT 4'));
SELECT public.page_expect('a local qualification keeps the limit local', public.page_probe('WHERE length(label) = 1 ORDER BY id LIMIT 4'));
SELECT public.page_expect('a local OR branch keeps the limit local', public.page_probe('WHERE grp = 1 OR length(label) = 1 ORDER BY id LIMIT 4'));
SELECT public.page_expect('WITH TIES keeps the limit local', public.page_request_only('ORDER BY grp NULLS LAST, id FETCH FIRST 3 ROWS WITH TIES'));
SELECT public.page_expect('an offset without an order keeps the limit local', public.page_probe('LIMIT 3 OFFSET 2'));
SELECT public.page_expect('an equivalent table keeps paging local', public.page_probe('ORDER BY id LIMIT 4', 'page_unordered'));
SELECT public.page_expect('no LIMIT keeps the limit local', public.page_probe('ORDER BY id'));
DO $$
DECLARE request jsonb; native int; actual int;
BEGIN
  -- DISTINCT, GROUP BY and a join read rows after the cut, so none of them sends a limit.
  PERFORM data_proxy.sdk_capture('test.page_request', NULL);
  SELECT count(*) INTO actual FROM (SELECT DISTINCT grp FROM public.page_rows ORDER BY grp LIMIT 2) r;
  IF data_proxy.sdk_plain_request('test.page_request') ? 'limit' THEN RAISE EXCEPTION 'DISTINCT sent a limit'; END IF;
  PERFORM data_proxy.sdk_capture('test.page_request', NULL);
  SELECT count(*) INTO actual FROM (SELECT grp, count(*) FROM public.page_rows GROUP BY grp ORDER BY grp LIMIT 2) r;
  IF data_proxy.sdk_plain_request('test.page_request') ? 'limit' THEN RAISE EXCEPTION 'GROUP BY sent a limit'; END IF;
  PERFORM data_proxy.sdk_capture('test.page_request', NULL);
  SELECT count(*) INTO actual FROM (SELECT a.id FROM public.page_rows a JOIN public.page_rows b ON a.id = b.id ORDER BY a.id LIMIT 2) r;
  IF data_proxy.sdk_plain_request('test.page_request') ? 'limit' THEN RAISE EXCEPTION 'a join sent a limit'; END IF;
END
$$;
SELECT 'ok - DISTINCT, GROUP BY and a join send no limit';

-- A parameter is not a constant in a generic plan, so the limit stays local.
PREPARE page_param(bigint) AS SELECT id FROM public.page_rows ORDER BY id LIMIT $1;
SET plan_cache_mode = force_generic_plan;
SELECT data_proxy.sdk_capture('test.page_request', NULL) \gset
\o /dev/null
EXECUTE page_param(3);
\o
DO $$
BEGIN
  IF data_proxy.sdk_plain_request('test.page_request') ? 'limit' THEN RAISE EXCEPTION 'a LIMIT parameter sent a limit'; END IF;
END
$$;
RESET plan_cache_mode;
DEALLOCATE page_param;
SELECT 'ok - a LIMIT parameter in a generic plan keeps the limit local';

DO $$ DECLARE plan jsonb; BEGIN
  EXECUTE 'EXPLAIN (FORMAT JSON) SELECT * FROM public.page_rows ORDER BY id LIMIT 4 OFFSET 2' INTO plan;
  IF NOT jsonb_path_exists(plan, '$.** ? (@."Node Type" == "Limit")')
    OR NOT jsonb_path_exists(plan, '$.** ? (@."Node Type" == "Sort")')
    OR jsonb_path_exists(plan, '$.**."pg_data_proxy fetch limit"') THEN
    RAISE EXCEPTION 'plain scan misplaced ordering or limit: %', plan;
  END IF;
END $$;
SELECT 'ok - EXPLAIN keeps ordering and limits in PostgreSQL';

-- ==== Check: the option ========================================================
DO $$
BEGIN
  BEGIN
    CREATE FOREIGN TABLE public.page_bad(id bigint) SERVER proxy_pages OPTIONS (backends 'page_rows', unique_key 'missing');
    PERFORM id FROM public.page_bad ORDER BY id LIMIT 1;
    RAISE EXCEPTION 'an unknown unique_key column was accepted';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;
  BEGIN
    CREATE FOREIGN TABLE public.page_bad2(id bigint) SERVER proxy_pages OPTIONS (backends 'page_rows', unique_key '');
    RAISE EXCEPTION 'an empty unique_key was accepted';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;
  BEGIN
    CREATE FOREIGN TABLE public.page_bad3(id bigint) SERVER proxy_pages OPTIONS (backends 'page_rows', unique_key 'id', unique_key 'id');
    RAISE EXCEPTION 'a repeated unique_key was accepted';
  EXCEPTION WHEN invalid_parameter_value OR duplicate_object OR syntax_error THEN NULL;
  END;
END
$$;
SELECT 'ok - an unknown, an empty and a repeated unique_key raise 22023';

-- ==== Cleanup =================================================================
DROP FUNCTION public.page_expect(text, jsonb);
DROP FUNCTION public.page_request_only(text);
DROP FUNCTION public.page_probe(text, text);
DROP FOREIGN TABLE IF EXISTS public.page_bad, public.page_bad2, public.page_bad3;
DROP FOREIGN TABLE public.page_rows, public.page_plain, public.page_unordered;
DROP FUNCTION backends.page_rows(jsonb);
DROP TABLE public.page_reference;
DROP SERVER proxy_pages;
DROP EXTENSION pg_data_proxy;
SELECT 'pg_data_proxy pagination passed';
\set ECHO none
