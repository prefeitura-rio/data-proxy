\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on

-- =============================================================================
-- identity: one backend never carries one caller's rows, settings or plans to the next caller.
--
-- Proves:
--   * Scans under the subjects a, b, a, none and b on one backend return only the rows of the
--     current subject. The reader tags each row with the subject, so a leaked row shows at once.
--   * After a scan that fails for one subject, the next subject sees only its own rows.
--   * A nested-loop rescan under a claim that changes between outer rows reads the reader again
--     and returns the rows of the current subject.
--   * A generic prepared plan and an open cursor of one subject do not change what the next
--     subject reads, and the cursor keeps returning its own rows.
--   * After SET LOCAL ends with its transaction, the claim is gone and the scan sees no rows.
--   * Pushdown on and off give the same isolation.
--
-- Reach: this is one backend that serves many callers in turn, as a transaction pooler does.
-- A real pooler, with its own session state, is not part of this test.
--
-- Needs:  only the extension. No application, no DuckDB.
-- Output: each `ok - ...` line in expected/identity.out is one passed group of checks.
-- =============================================================================

SET client_min_messages = warning;

-- ==== Fixture =================================================================
CREATE EXTENSION pg_data_proxy;
CREATE SERVER proxy_identity FOREIGN DATA WRAPPER pg_data_proxy;
CREATE ROLE proxy_identity_user;

-- Reader: returns two rows tagged with the subject of the current claim. The subject `broken` raises
-- an error, and the subject `none` or a missing claim returns no rows.
CREATE FUNCTION data_proxy.identity_scan(request jsonb)
RETURNS TABLE(id bigint, owner text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
  subject text := nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'sub';
BEGIN
  IF subject = 'broken' THEN
    RAISE EXCEPTION 'reader failed for the broken subject' USING ERRCODE = 'P0001';
  END IF;
  IF subject IS NULL OR subject = 'none' THEN
    RETURN;
  END IF;
  RETURN QUERY SELECT n::bigint, subject FROM generate_series(1, 2) AS n;
END
$$;
REVOKE ALL ON FUNCTION data_proxy.identity_scan(jsonb) FROM public;
GRANT USAGE ON SCHEMA data_proxy TO proxy_identity_user;
GRANT EXECUTE ON FUNCTION data_proxy.identity_scan(jsonb) TO proxy_identity_user;
CREATE FOREIGN TABLE public.identity_rows(id bigint, owner text)
SERVER proxy_identity OPTIONS (read_function 'data_proxy.identity_scan');
GRANT SELECT ON public.identity_rows TO proxy_identity_user;

-- Helper: raise when a check fails, otherwise print `ok - <label>`.
CREATE FUNCTION public.test_ok(label text, passed boolean) RETURNS text
LANGUAGE plpgsql AS $$
BEGIN
  IF passed IS NOT TRUE THEN RAISE EXCEPTION 'check failed: %', label; END IF;
  RETURN 'ok - ' || label;
END
$$;

-- Helper: set the claim and return the distinct owners that one scan returns, or `error <SQLSTATE>`.
-- An empty subject removes the claim, so the reader sees a missing claim.
CREATE FUNCTION public.identity_seen(subject text) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE seen text;
BEGIN
  PERFORM set_config('request.jwt.claims', CASE WHEN subject = '' THEN '' ELSE jsonb_build_object('sub', subject)::text END, false);
  BEGIN
    SELECT coalesce(string_agg(DISTINCT owner, ','), '-') INTO seen FROM public.identity_rows;
  EXCEPTION WHEN OTHERS THEN
    RETURN 'error ' || SQLSTATE;
  END;
  RETURN seen;
END
$$;

-- Helper: run each case as `subject -> expected` in order on this backend, and report every mismatch.
CREATE FUNCTION public.identity_sequence(label text, subjects text[], expected text[]) RETURNS text
LANGUAGE plpgsql AS $$
DECLARE position int; seen text; failures text := '';
BEGIN
  FOR position IN 1..cardinality(subjects) LOOP
    seen := public.identity_seen(subjects[position]);
    IF seen IS DISTINCT FROM expected[position] THEN
      failures := failures || format(E'\n  step %s subject %s: expected %s, saw %s', position, subjects[position], expected[position], seen);
    END IF;
  END LOOP;
  IF failures <> '' THEN RAISE EXCEPTION 'identity leak in %:%', label, failures; END IF;
  RETURN 'ok - ' || label;
END
$$;

-- ==== Check: subject switches on one backend ==================================
SET ROLE proxy_identity_user;
SELECT public.identity_sequence('subjects a, b, a, none and b each see only their own rows',
  ARRAY['a','b','a','none','b'], ARRAY['a','b','a','-','b']);
SELECT public.identity_sequence('a failing subject leaves no rows or state for the next subject',
  ARRAY['a','broken','b','broken','a'], ARRAY['a','error P0001','b','error P0001','a']);
SELECT public.identity_sequence('a missing claim sees no rows after a subject',
  ARRAY['a','','b'], ARRAY['a','-','b']);

-- ==== Check: rescans under a changing claim ===================================
-- The outer row sets the claim, then the inner foreign scan runs. A cached result would repeat the first subject.
SET enable_hashjoin = off;
SET enable_mergejoin = off;
SET enable_material = off;
SELECT public.test_ok('a nested-loop rescan reads the reader again for each outer subject',
  string_agg(outer_rows.subject || ':' || f.owner, ',' ORDER BY outer_rows.n, f.id) = 'a:a,a:a,b:b,b:b,c:c,c:c')
FROM (VALUES (1, 'a'), (2, 'b'), (3, 'c')) AS outer_rows(n, subject)
CROSS JOIN LATERAL (
  SELECT id, owner FROM public.identity_rows
  WHERE set_config('request.jwt.claims', jsonb_build_object('sub', outer_rows.subject)::text, false) IS NOT NULL
) AS f;
RESET enable_hashjoin;
RESET enable_mergejoin;
RESET enable_material;

-- ==== Check: prepared plans and cursors =======================================
SET plan_cache_mode = force_generic_plan;
PREPARE identity_plan AS SELECT string_agg(DISTINCT owner, ',') FROM public.identity_rows;
SET request.jwt.claims = '{"sub":"a"}';
EXECUTE identity_plan;
SET request.jwt.claims = '{"sub":"b"}';
EXECUTE identity_plan;
DEALLOCATE identity_plan;
RESET plan_cache_mode;
\echo ok - one generic plan returned a for subject a, then b for subject b

-- A cursor opened as `a` keeps returning its own rows after the claim changes to `b`.
BEGIN;
SET request.jwt.claims = '{"sub":"a"}';
DECLARE identity_cursor CURSOR FOR SELECT id, owner FROM public.identity_rows ORDER BY id;
FETCH 1 FROM identity_cursor;
SET request.jwt.claims = '{"sub":"b"}';
FETCH 1 FROM identity_cursor;
SELECT public.identity_seen('b');
COMMIT;
\echo ok - a cursor of subject a kept its rows while subject b scanned

-- ==== Check: SET LOCAL ends with the transaction ==============================
RESET request.jwt.claims;
BEGIN;
SET LOCAL request.jwt.claims = '{"sub":"a"}';
SELECT string_agg(DISTINCT owner, ',') FROM public.identity_rows;
COMMIT;
SELECT coalesce(string_agg(DISTINCT owner, ','), '-') FROM public.identity_rows;
\echo ok - after the transaction, the claim of SET LOCAL is gone and the scan sees no rows

-- ==== Check: pushdown off gives the same isolation ============================
RESET ROLE;
SET pg_data_proxy.pushdown = off;
SET ROLE proxy_identity_user;
SELECT public.identity_sequence('with pushdown off, subjects a, b and none stay isolated',
  ARRAY['a','b','none','a'], ARRAY['a','b','-','a']);
RESET ROLE;
RESET pg_data_proxy.pushdown;

-- ==== Cleanup =================================================================
RESET request.jwt.claims;
DROP FUNCTION public.identity_sequence(text, text[], text[]);
DROP FUNCTION public.test_ok(text, boolean);
DROP FUNCTION public.identity_seen(text);
DROP FOREIGN TABLE public.identity_rows;
DROP FUNCTION data_proxy.identity_scan(jsonb);
REVOKE USAGE ON SCHEMA data_proxy FROM proxy_identity_user;
DROP ROLE proxy_identity_user;
DROP SERVER proxy_identity;
DROP EXTENSION pg_data_proxy;
SELECT 'pg_data_proxy identity isolation passed';
\set ECHO none
