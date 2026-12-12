\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on

-- =============================================================================
-- pushdown: one GUC and one table option turn every pushdown off.
--
-- Proves:
--   * With pg_data_proxy.pushdown off, or the table option pushdown 'false', predicates,
--     ordering and aggregates stay in PostgreSQL. The request holds no predicate and no
--     ordering key, no aggregate runs remotely, and every result equals the native table.
--   * EXPLAIN names the controlling setting. The GUC wins when both are off.
--   * With both on, the same queries push down. This is the control for the cases above.
--   * Only a superuser changes the GUC. An invalid GUC or option value is rejected.
--   * A generic prepared plan keeps the setting it was planned with. ALTER FOREIGN TABLE
--     invalidates it and the next execution plans again.
--   * Disabling pushdown does not skip the reader. A denied subject still gets no rows.
--
-- Reach: the switch disables optimization only. The per-feature GUCs and the resource
-- budgets of S35 are not part of this test.
--
-- Needs:  only the extension. No application, no DuckDB.
-- Output: each `ok - ...` line in expected/pushdown.out is one passed group of checks.
-- =============================================================================

SET client_min_messages = warning;

-- ==== Fixture =================================================================
CREATE EXTENSION pg_data_proxy;
CREATE SERVER proxy_pushdown FOREIGN DATA WRAPPER pg_data_proxy;
CREATE ROLE proxy_pushdown_user;
CREATE TABLE public.pushdown_reference(id bigint, flag boolean, payload text);
INSERT INTO public.pushdown_reference VALUES
  (3,NULL,'three'), (1,true,'one'), (NULL,false,'nil'), (1,false,'other'), (2,true,'two');

-- Reader: records the request and applies it over the native table. A denied subject gets no rows.
CREATE FUNCTION data_proxy.pushdown_rows(request jsonb)
RETURNS TABLE(id bigint, flag boolean, payload text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE
  item jsonb;
  conditions text[] := ARRAY[]::text[];
  ordering text[] := ARRAY[]::text[];
BEGIN
  PERFORM set_config('test.pushdown_request', request::text, false);
  IF current_setting('request.jwt.claims', true)::jsonb ->> 'sub' = 'denied' THEN
    RETURN;
  END IF;
  FOR item IN SELECT jsonb_array_elements(request -> 'predicates') LOOP
    conditions := array_append(conditions, format('%I %s %L::bigint', item ->> 'column',
      CASE item ->> 'operator' WHEN 'gt' THEN '>' WHEN 'lt' THEN '<' WHEN 'eq' THEN '=' ELSE 'IS NOT DISTINCT FROM' END,
      item ->> 'value'));
  END LOOP;
  FOR item IN SELECT jsonb_array_elements(request -> 'order_by') LOOP
    ordering := array_append(ordering, format('%I %s NULLS %s', item ->> 'column', item ->> 'direction', item ->> 'nulls'));
  END LOOP;
  RETURN QUERY EXECUTE 'SELECT * FROM public.pushdown_reference'
    || CASE WHEN cardinality(conditions) = 0 THEN '' ELSE ' WHERE ' || array_to_string(conditions, ' AND ') END
    || CASE WHEN cardinality(ordering) = 0 THEN '' ELSE ' ORDER BY ' || array_to_string(ordering, ', ') END;
END
$$;

-- Aggregate reader: computes count(*) and sum(id) over the native table, with the pushed predicates.
CREATE FUNCTION data_proxy.pushdown_results(request jsonb) RETURNS TABLE(result text[])
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
BEGIN
  PERFORM set_config('test.pushdown_request', request::text, false);
  RETURN QUERY SELECT ARRAY[count(*)::text, coalesce(sum(r.id)::text, '')] FROM public.pushdown_reference r
    WHERE coalesce((SELECT bool_and(coalesce(r.id > (p ->> 'value')::bigint, false)) FROM jsonb_array_elements(request -> 'predicates') p), true);
END
$$;
REVOKE ALL ON FUNCTION data_proxy.pushdown_rows(jsonb), data_proxy.pushdown_results(jsonb) FROM public;
GRANT USAGE ON SCHEMA data_proxy TO proxy_pushdown_user;
GRANT EXECUTE ON FUNCTION data_proxy.pushdown_rows(jsonb), data_proxy.pushdown_results(jsonb) TO proxy_pushdown_user;
CREATE FOREIGN TABLE public.pushdown_rows(id bigint, flag boolean, payload text)
SERVER proxy_pushdown OPTIONS (read_function 'data_proxy.pushdown_rows',
  aggregate_function 'data_proxy.pushdown_results', aggregation 'true', ordering 'true');
GRANT SELECT ON public.pushdown_rows, public.pushdown_reference TO proxy_pushdown_user;

-- Helper: the last request of the reader and the reasons of the plan, for one query.
CREATE FUNCTION public.pushdown_probe(query text, OUT request jsonb, OUT reasons text, OUT rows_equal boolean, OUT detail text)
LANGUAGE plpgsql AS $$
DECLARE plan jsonb; actual jsonb; expected jsonb;
BEGIN
  EXECUTE 'EXPLAIN (FORMAT JSON) ' || query INTO plan;
  SELECT node ->> 'pg_data_proxy local reasons' INTO reasons
    FROM jsonb_path_query(plan, 'strict $.**') AS node WHERE jsonb_typeof(node) = 'object' AND node ? 'pg_data_proxy local reasons' LIMIT 1;
  EXECUTE 'SELECT jsonb_agg(to_jsonb(r)) FROM (' || query || ') r' INTO actual;
  request := current_setting('test.pushdown_request')::jsonb;
  EXECUTE 'SELECT jsonb_agg(to_jsonb(r)) FROM (' || replace(query, 'public.pushdown_rows', 'public.pushdown_reference') || ') r' INTO expected;
  rows_equal := actual IS NOT DISTINCT FROM expected;
  detail := format('%s versus %s', actual, expected);
END
$$;

CREATE TABLE public.pushdown_cases(ord serial, label text, query text, pushed jsonb);
INSERT INTO public.pushdown_cases(label, query, pushed) VALUES
  ('a predicate', 'SELECT id FROM public.pushdown_rows WHERE id > 1', '{"operation":"scan","version":4,"predicates":[{"column":"id","operator":"gt","type":"bigint","value":"1"}]}'),
  ('an ordering', 'SELECT id FROM public.pushdown_rows ORDER BY id DESC NULLS LAST', '{"operation":"scan","version":4,"order_by":[{"column":"id","type":"bigint","direction":"desc","nulls":"last"}]}'),
  ('an aggregate', 'SELECT count(*), sum(id) FROM public.pushdown_rows WHERE id > 1', NULL);

-- ==== Check: the control with pushdown on =====================================
DO $$
DECLARE c public.pushdown_cases; p record;
BEGIN
  FOR c IN SELECT * FROM public.pushdown_cases ORDER BY ord LOOP
    SELECT * INTO p FROM public.pushdown_probe(c.query);
    IF NOT p.rows_equal OR p.reasons <> 'none' THEN
      RAISE EXCEPTION 'control failed for %: equal %, reasons %, %', c.label, p.rows_equal, p.reasons, p.detail;
    END IF;
    IF c.pushed IS NOT NULL AND p.request IS DISTINCT FROM c.pushed THEN
      RAISE EXCEPTION 'control request for %: %', c.label, p.request;
    END IF;
  END LOOP;
END
$$;
\echo ok - with pushdown on, the predicate, the ordering and the aggregate reach the reader

-- ==== Check: each control turns pushdown off ==================================
CREATE FUNCTION public.assert_local(setting text, expected_reason text) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE c public.pushdown_cases; p record;
BEGIN
  FOR c IN SELECT * FROM public.pushdown_cases ORDER BY ord LOOP
    SELECT * INTO p FROM public.pushdown_probe(c.query);
    IF NOT p.rows_equal THEN
      RAISE EXCEPTION '% % changed the result of %', setting, expected_reason, c.label;
    END IF;
    IF p.reasons NOT LIKE '%' || expected_reason || '%' THEN
      RAISE EXCEPTION '% did not name %: %', c.label, expected_reason, p.reasons;
    END IF;
    IF p.request ? 'predicates' OR p.request ? 'order_by' OR p.request ? 'aggregates' THEN
      RAISE EXCEPTION '% pushed % anyway: %', setting, c.label, p.request;
    END IF;
  END LOOP;
END
$$;

SET pg_data_proxy.pushdown = off;
\o /dev/null
SELECT public.assert_local('the GUC', 'pg_data_proxy.pushdown off');
\o
RESET pg_data_proxy.pushdown;
\echo ok - the GUC off keeps predicates, ordering and aggregates local, with equal results and a named reason

ALTER FOREIGN TABLE public.pushdown_rows OPTIONS (ADD pushdown 'false');
\o /dev/null
SELECT public.assert_local('the table option', 'table option pushdown off');
\o
\echo ok - the table option off keeps predicates, ordering and aggregates local, with equal results and a named reason

SET pg_data_proxy.pushdown = off;
SELECT (public.pushdown_probe('SELECT id FROM public.pushdown_rows WHERE id > 1')).reasons NOT LIKE '%table option%' AS guc_wins \gset
RESET pg_data_proxy.pushdown;
\if :guc_wins
  \echo ok - the GUC wins when the GUC and the table option are both off
\else
  \echo not ok - the table option reason hid the GUC reason
  \quit 1
\endif

ALTER FOREIGN TABLE public.pushdown_rows OPTIONS (SET pushdown 'true');
SET pg_data_proxy.pushdown = off;
SELECT (public.pushdown_probe('SELECT id FROM public.pushdown_rows WHERE id > 1')).reasons LIKE '%pg_data_proxy.pushdown off%' AS guc_alone \gset
RESET pg_data_proxy.pushdown;
\if :guc_alone
  \echo ok - the GUC off beats a table option that is on
\else
  \echo not ok - a table option that is on re-enabled pushdown
  \quit 1
\endif

-- ==== Check: privileges and invalid values ====================================
SET ROLE proxy_pushdown_user;
\set VERBOSITY sqlstate
\set ON_ERROR_STOP off
\echo expect SQLSTATE 42501 (insufficient_privilege) for a non-superuser SET:
SET pg_data_proxy.pushdown = off;
\echo expect SQLSTATE 22023 (invalid_parameter_value) for an invalid GUC value:
RESET ROLE;
SET pg_data_proxy.pushdown = maybe;
\echo expect SQLSTATE 42601 (syntax_error, from defGetBoolean) for an invalid table option value:
ALTER FOREIGN TABLE public.pushdown_rows OPTIONS (SET pushdown 'maybe');
\echo expect SQLSTATE 42710 (duplicate_object) for a repeated table option, which PostgreSQL rejects before the validator:
CREATE FOREIGN TABLE public.pushdown_twice(id bigint) SERVER proxy_pushdown
OPTIONS (read_function 'data_proxy.pushdown_rows', pushdown 'true', pushdown 'false');
\set ON_ERROR_STOP on
\set VERBOSITY default
\echo ok - only a superuser sets the GUC, and invalid values are rejected

-- ==== Check: prepared plans ===================================================
\o /dev/null
SET plan_cache_mode = force_generic_plan;
PREPARE pushdown_plan(bigint) AS SELECT id FROM public.pushdown_rows WHERE id > $1 ORDER BY id;
EXECUTE pushdown_plan(1);
SELECT current_setting('test.pushdown_request')::jsonb ? 'predicates' AS pushed_when_planned \gset
SET pg_data_proxy.pushdown = off;
EXECUTE pushdown_plan(1);
SELECT current_setting('test.pushdown_request')::jsonb ? 'predicates' AS pushed_after_guc \gset
RESET pg_data_proxy.pushdown;
ALTER FOREIGN TABLE public.pushdown_rows OPTIONS (SET pushdown 'false');
EXECUTE pushdown_plan(1);
SELECT current_setting('test.pushdown_request')::jsonb ? 'predicates' AS pushed_after_option \gset
DEALLOCATE pushdown_plan;
\o
RESET plan_cache_mode;
ALTER FOREIGN TABLE public.pushdown_rows OPTIONS (SET pushdown 'true');
\if :pushed_when_planned
\else
  \echo not ok - the generic plan did not push when planned
  \quit 1
\endif
-- debug_discard_caches rebuilds every plan, so the generic plan cannot keep its setting then.
SELECT current_setting('debug_discard_caches')::int = 0 AS stable_plans \gset
\if :pushed_after_guc
\elif :stable_plans
  \echo not ok - the GUC changed a cached generic plan
  \quit 1
\endif
\echo ok - a generic plan keeps the setting it was planned with when the GUC changes, unless the server rebuilds every plan
\if :pushed_after_option
  \echo not ok - ALTER FOREIGN TABLE did not invalidate the cached plan
  \quit 1
\else
  \echo ok - ALTER FOREIGN TABLE invalidates a cached plan, and the next execution plans again
\endif

-- ==== Check: authorization stays ==============================================
-- Disabling pushdown must still call the reader, so its subject check still applies.
SET pg_data_proxy.pushdown = off;
\echo denied subject counts 0 rows
SET request.jwt.claims = '{"sub":"denied"}';
SELECT count(*) FROM public.pushdown_rows;
\echo subject all counts 5 rows
SET request.jwt.claims = '{"sub":"all"}';
SELECT count(*) FROM public.pushdown_rows;
RESET pg_data_proxy.pushdown;
\echo ok - with pushdown off, the reader still decides each subject

-- ==== Cleanup =================================================================
DROP TABLE public.pushdown_cases;
DROP FUNCTION public.assert_local(text, text);
DROP FUNCTION public.pushdown_probe(text);
DROP FOREIGN TABLE public.pushdown_rows;
DROP FUNCTION data_proxy.pushdown_results(jsonb);
DROP FUNCTION data_proxy.pushdown_rows(jsonb);
DROP TABLE public.pushdown_reference;
REVOKE USAGE ON SCHEMA data_proxy FROM proxy_pushdown_user;
DROP ROLE proxy_pushdown_user;
DROP SERVER proxy_pushdown;
DROP EXTENSION pg_data_proxy;
SELECT 'pg_data_proxy pushdown switches passed';
\set ECHO none
