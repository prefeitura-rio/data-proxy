\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on

-- =============================================================================
-- predicates: which WHERE clauses reach the reader, and in which encoding.
--
-- Proves:
--   * A comparison of a bigint or boolean column with a constant or parameter is
--     pushed: eq, neq, lt, lte, gt, gte, is_null, is_not_null, eq_any and neq_all.
--   * A bigint column accepts smallint and integer operands as exact widened strings.
--   * Anything else stays local and sends no predicate: OR, casts, collations, NOT,
--     LIKE-style functions, non-boolean and non-bigint columns, boolean ordering, ANY
--     with another operator, and user operators that only look like built-ins.
--   * int64 bounds stay exact strings. NULL, empty and multidimensional arrays keep
--     their meaning. A generic plan rebinds each parameter on each execution.
--
-- Needs:  only the extension. No application, no DuckDB.
-- Output: each `ok - ...` line in expected/predicates.out is one passed group of checks.
-- Reading: `assert_predicates('{...}')` after a query states the exact request that
--         the reader received for that query.
-- =============================================================================

-- Silence query output. \echo labels still print, because \echo ignores \o.
\o /dev/null
SET client_min_messages = warning;

-- ==== Fixture =================================================================
CREATE EXTENSION pg_data_proxy;
\getenv regression_input PG_ABS_SRCDIR
\ir :regression_input/fixtures/sdk.sql
CREATE SERVER proxy_predicates FOREIGN DATA WRAPPER pg_data_proxy;

CREATE TABLE public.predicate_reference(id bigint, flag boolean, payload text);
INSERT INTO public.predicate_reference VALUES (1,true,'one'),(2,false,NULL),(3,NULL,'three'),(NULL,true,'null-id');
CREATE FUNCTION backends.predicate_rows(request jsonb) RETURNS SETOF record
LANGUAGE plpgsql STABLE SET search_path = pg_catalog AS $$
BEGIN
  PERFORM data_proxy.sdk_capture('test.predicate_request', request);
  RETURN QUERY SELECT * FROM public.predicate_reference;
END $$;
CREATE FOREIGN TABLE public.predicate_rows(id bigint, flag boolean, payload text)
SERVER proxy_predicates OPTIONS (backends 'predicate_rows');
DO $$ BEGIN PERFORM data_proxy.sdk_bind('public.predicate_rows', 'backends.predicate_rows(jsonb)'); END $$;
CREATE FUNCTION data_proxy.assert_predicate_query(query text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE actual jsonb; expected jsonb;
BEGIN
  PERFORM data_proxy.sdk_capture('test.predicate_request', NULL);
  EXECUTE 'SELECT coalesce(jsonb_agg(to_jsonb(r) ORDER BY to_jsonb(r)::text), ''[]'') FROM (' || query || ') r' INTO actual;
  EXECUTE 'SELECT coalesce(jsonb_agg(to_jsonb(r) ORDER BY to_jsonb(r)::text), ''[]'') FROM (' || replace(query, 'public.predicate_rows', 'public.predicate_reference') || ') r' INTO expected;
  IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION 'predicate rows differ: % / % for %', actual, expected, query; END IF;
  PERFORM data_proxy.sdk_plain_request('test.predicate_request');
END $$;
CREATE FUNCTION data_proxy.assert_prepared_predicate(command text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE actual jsonb := '[]'; expected jsonb := '[]'; item record;
BEGIN
  PERFORM data_proxy.sdk_capture('test.predicate_request', NULL);
  FOR item IN EXECUTE command LOOP actual := actual || jsonb_build_array(to_jsonb(item)); END LOOP;
  FOR item IN EXECUTE regexp_replace(command, '^EXECUTE ', 'EXECUTE native_') LOOP expected := expected || jsonb_build_array(to_jsonb(item)); END LOOP;
  IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION 'prepared predicate differs: % / % for %', actual, expected, command; END IF;
  PERFORM data_proxy.sdk_plain_request('test.predicate_request');
END $$;

-- ==== Check: pushed and local predicates ======================================
EXPLAIN (ANALYZE, FORMAT JSON) SELECT id FROM public.predicate_rows WHERE id > 1 AND length(payload) > 0;
SELECT data_proxy.assert_predicate_query($predicate$SELECT id FROM public.predicate_rows WHERE id > 1$predicate$);
SELECT data_proxy.assert_predicate_query($predicate$SELECT id FROM public.predicate_rows WHERE id <= 2::smallint$predicate$);
SELECT data_proxy.assert_predicate_query($predicate$SELECT id FROM public.predicate_rows WHERE id <> 2::bigint$predicate$);
SELECT data_proxy.assert_predicate_query($predicate$SELECT id FROM public.predicate_rows WHERE id IS NULL$predicate$);
SELECT data_proxy.assert_predicate_query($predicate$SELECT id FROM public.predicate_rows WHERE flag IS NOT NULL$predicate$);
SELECT data_proxy.assert_predicate_query($predicate$SELECT id FROM public.predicate_rows WHERE id > 1 AND length(payload) > 0$predicate$);
SELECT data_proxy.assert_predicate_query($predicate$SELECT id FROM public.predicate_rows WHERE id = 1 OR flag IS NULL$predicate$);
SELECT data_proxy.assert_predicate_query($predicate$SELECT id FROM public.predicate_rows WHERE id = 1 OR length(payload) > 0$predicate$);
SELECT data_proxy.assert_predicate_query($predicate$SELECT id FROM public.predicate_rows WHERE id = ANY(ARRAY[1,2]::bigint[])$predicate$);
SELECT data_proxy.assert_predicate_query($predicate$SELECT id FROM public.predicate_rows WHERE id::text = '2'$predicate$);
SELECT data_proxy.assert_predicate_query($predicate$SELECT id FROM public.predicate_rows WHERE payload COLLATE "C" > 'one'$predicate$);
SELECT data_proxy.assert_predicate_query($predicate$SELECT id FROM public.predicate_rows WHERE NOT (length(payload) = 3)$predicate$);

\echo ok - bigint, boolean, OR, casts, ranges and functions keep native predicate results

-- ==== Check: look-alike user operators ========================================
-- A matching operator spelling outside pg_catalog must not become a built-in predicate.
CREATE FUNCTION public.predicate_gt(bigint, integer) RETURNS boolean
LANGUAGE plpgsql IMMUTABLE AS 'BEGIN RETURN $1 < $2; END';
CREATE OPERATOR public.> (LEFTARG=bigint, RIGHTARG=integer, FUNCTION=public.predicate_gt);
SELECT data_proxy.assert_predicate_query($predicate$SELECT id FROM public.predicate_rows WHERE id OPERATOR(public.>) 2$predicate$);
CREATE OPERATOR public.= (LEFTARG=bigint, RIGHTARG=integer, FUNCTION=public.predicate_gt);
SELECT data_proxy.assert_predicate_query($predicate$SELECT id FROM public.predicate_rows WHERE id OPERATOR(public.=) ANY(ARRAY[1,2])$predicate$);
DROP OPERATOR public.= (bigint, integer);
DROP OPERATOR public.> (bigint, integer);
DROP FUNCTION public.predicate_gt(bigint, integer);
CREATE OPERATOR public.= (LEFTARG=bigint, RIGHTARG=bigint, FUNCTION=pg_catalog.int8eq);
SELECT data_proxy.assert_predicate_query($predicate$SELECT id FROM public.predicate_rows WHERE id OPERATOR(public.=) 2::bigint$predicate$);
SELECT data_proxy.assert_predicate_query($predicate$SELECT id FROM public.predicate_rows WHERE id OPERATOR(public.=) ANY(ARRAY[1,2]::bigint[])$predicate$);
DROP OPERATOR public.= (bigint,bigint);

\echo ok - user operators named > and = are never pushed, also with int8eq as the function

-- A built-in operator is pushed also when it is written with its schema, and a user operator is not pushed under any
-- name, in any schema, also when its function is a built-in comparison. The rule is the operator OID: every operator
-- that initdb creates is below FirstGenbkiObjectId, and every operator that a user creates is above it.
SELECT data_proxy.assert_predicate_query($predicate$SELECT id FROM public.predicate_rows WHERE id OPERATOR(pg_catalog.=) 2::bigint$predicate$);
CREATE SCHEMA predicate_shadow;
CREATE OPERATOR predicate_shadow.=== (LEFTARG=bigint, RIGHTARG=bigint, FUNCTION=pg_catalog.int8eq);
SELECT data_proxy.assert_predicate_query($predicate$SELECT id FROM public.predicate_rows WHERE id OPERATOR(predicate_shadow.===) 2::bigint$predicate$);
SELECT data_proxy.assert_predicate_query($predicate$SELECT id FROM public.predicate_rows WHERE id OPERATOR(predicate_shadow.===) ANY(ARRAY[1,2]::bigint[])$predicate$);
DROP OPERATOR predicate_shadow.=== (bigint, bigint);
DROP SCHEMA predicate_shadow;
\echo ok - built-in and user operators keep their PostgreSQL semantics

-- A built-in cross-type operator pushes by its btree strategy, and the negation of an equality pushes as neq. A user
-- operator with the same name and the same function does not.
SELECT data_proxy.assert_predicate_query($predicate$SELECT id FROM public.predicate_rows WHERE id <> 2::integer$predicate$);
SELECT data_proxy.assert_predicate_query($predicate$SELECT id FROM public.predicate_rows WHERE id >= 2::smallint$predicate$);
CREATE OPERATOR public.<> (LEFTARG=bigint, RIGHTARG=bigint, FUNCTION=pg_catalog.int8ne);
SELECT data_proxy.assert_predicate_query($predicate$SELECT id FROM public.predicate_rows WHERE id OPERATOR(public.<>) 2::bigint$predicate$);
DROP OPERATOR public.<> (bigint, bigint);
\echo ok - cross-type, negated and user operators keep their native semantics

-- PostgreSQL lets a user add an operator to the default btree family of a type. Its strategy is then 1 to 5, as for a
-- built-in one, so only its OID keeps it local. The operator compares a bigint with a numeric, which no built-in
-- operator of the family does.
CREATE FUNCTION public.predicate_gt_numeric(bigint, numeric) RETURNS boolean
LANGUAGE sql IMMUTABLE AS 'SELECT $1::numeric > $2';
CREATE OPERATOR public.#> (LEFTARG=bigint, RIGHTARG=numeric, FUNCTION=public.predicate_gt_numeric);
ALTER OPERATOR FAMILY pg_catalog.integer_ops USING btree
  ADD OPERATOR 5 public.#> (bigint, numeric), FUNCTION 1 (bigint, numeric) pg_catalog.btint8cmp(bigint, bigint);
SELECT data_proxy.assert_predicate_query($predicate$SELECT id FROM public.predicate_rows WHERE id OPERATOR(public.#>) 1::numeric$predicate$);
ALTER OPERATOR FAMILY pg_catalog.integer_ops USING btree DROP OPERATOR 5 (bigint, numeric);
ALTER OPERATOR FAMILY pg_catalog.integer_ops USING btree DROP FUNCTION 1 (bigint, numeric);
DROP OPERATOR public.#> (bigint, numeric);
DROP FUNCTION public.predicate_gt_numeric(bigint, numeric);
\echo ok - a user operator inside the default btree family stays local, whatever its strategy

-- ==== Check: generic plans rebind parameters ==================================
SET plan_cache_mode = force_generic_plan;
PREPARE predicate_parameter(bigint) AS SELECT id FROM public.predicate_rows WHERE id > $1;
PREPARE native_predicate_parameter(bigint) AS SELECT id FROM public.predicate_reference WHERE id > $1;
SELECT data_proxy.assert_prepared_predicate($predicate$EXECUTE predicate_parameter(-9223372036854775808)$predicate$);
SELECT data_proxy.assert_prepared_predicate($predicate$EXECUTE predicate_parameter(9223372036854775807)$predicate$);
SELECT data_proxy.assert_prepared_predicate($predicate$EXECUTE predicate_parameter(NULL)$predicate$);
DEALLOCATE predicate_parameter;
DEALLOCATE native_predicate_parameter;
\echo ok - a bigint parameter keeps int64 bounds and NULL exact on every execution
PREPARE boolean_parameter(boolean) AS SELECT id FROM public.predicate_rows WHERE flag = $1;
PREPARE native_boolean_parameter(boolean) AS SELECT id FROM public.predicate_reference WHERE flag = $1;
SELECT data_proxy.assert_prepared_predicate($predicate$EXECUTE boolean_parameter(false)$predicate$);
SELECT data_proxy.assert_prepared_predicate($predicate$EXECUTE boolean_parameter(true)$predicate$);
SELECT data_proxy.assert_prepared_predicate($predicate$EXECUTE boolean_parameter(NULL)$predicate$);
DEALLOCATE boolean_parameter;
DEALLOCATE native_boolean_parameter;
\echo ok - a boolean parameter keeps true, false and NULL
PREPARE boolean_inequality(boolean) AS SELECT id FROM public.predicate_rows WHERE flag <> $1;
PREPARE native_boolean_inequality(boolean) AS SELECT id FROM public.predicate_reference WHERE flag <> $1;
SELECT data_proxy.assert_prepared_predicate($predicate$EXECUTE boolean_inequality(false)$predicate$);
DEALLOCATE boolean_inequality;
DEALLOCATE native_boolean_inequality;
\echo ok - a Boolean inequality keeps its native result
PREPARE array_parameter(bigint[]) AS SELECT id FROM public.predicate_rows WHERE id = ANY($1);
PREPARE native_array_parameter(bigint[]) AS SELECT id FROM public.predicate_reference WHERE id = ANY($1);
SELECT data_proxy.assert_prepared_predicate($predicate$EXECUTE array_parameter(ARRAY[1,NULL,3,1])$predicate$);
SELECT data_proxy.assert_prepared_predicate($predicate$EXECUTE array_parameter(ARRAY[]::bigint[])$predicate$);
SELECT data_proxy.assert_prepared_predicate($predicate$EXECUTE array_parameter(NULL)$predicate$);
SELECT data_proxy.assert_prepared_predicate($predicate$EXECUTE array_parameter('[-2:-1]={1,2}'::bigint[])$predicate$);
SELECT data_proxy.assert_prepared_predicate($predicate$EXECUTE array_parameter(ARRAY[[1,2],[3,NULL]])$predicate$);
SELECT data_proxy.assert_prepared_predicate($predicate$EXECUTE array_parameter(ARRAY[-9223372036854775808,9223372036854775807])$predicate$);
DEALLOCATE array_parameter;
DEALLOCATE native_array_parameter;
\echo ok - an array parameter keeps NULL members, empty, NULL, shifted bounds, 2-D shape and int64 bounds
PREPARE array_exclusion(bigint[]) AS SELECT id FROM public.predicate_rows WHERE id <> ALL($1);
PREPARE native_array_exclusion(bigint[]) AS SELECT id FROM public.predicate_reference WHERE id <> ALL($1);
SELECT data_proxy.assert_prepared_predicate($predicate$EXECUTE array_exclusion(ARRAY[1,2,3,4,5,6,7,8,9,10])$predicate$);
SELECT data_proxy.assert_prepared_predicate($predicate$EXECUTE array_exclusion(ARRAY[2,NULL])$predicate$);
SELECT data_proxy.assert_prepared_predicate($predicate$EXECUTE array_exclusion(ARRAY[]::bigint[])$predicate$);
SELECT data_proxy.assert_prepared_predicate($predicate$EXECUTE array_exclusion(NULL)$predicate$);
DEALLOCATE array_exclusion;
DEALLOCATE native_array_exclusion;
\echo ok - an exclusion array (neq_all) keeps 10 members, NULL, empty and NULL array
SELECT data_proxy.assert_predicate_query($predicate$SELECT id FROM public.predicate_rows WHERE id = ANY(ARRAY[1,2]::smallint[])$predicate$);
SELECT data_proxy.assert_predicate_query($predicate$SELECT id FROM public.predicate_rows WHERE id = ANY(ARRAY[1,2]::integer[])$predicate$);
\echo ok - smallint and integer arrays widen exactly to bigint
PREPARE boolean_membership(boolean[]) AS SELECT id FROM public.predicate_rows WHERE flag = ANY($1);
PREPARE native_boolean_membership(boolean[]) AS SELECT id FROM public.predicate_reference WHERE flag = ANY($1);
SELECT data_proxy.assert_prepared_predicate($predicate$EXECUTE boolean_membership(ARRAY[false,NULL])$predicate$);
SELECT data_proxy.assert_prepared_predicate($predicate$EXECUTE boolean_membership(ARRAY[true])$predicate$);
DEALLOCATE boolean_membership;
DEALLOCATE native_boolean_membership;
\echo ok - a boolean array keeps NULL and true
SELECT data_proxy.assert_predicate_query($predicate$SELECT id FROM public.predicate_rows WHERE id > ANY(ARRAY[1,2])$predicate$);
SELECT data_proxy.assert_predicate_query($predicate$SELECT id FROM public.predicate_rows WHERE payload = ANY(ARRAY['one','three'])$predicate$);
PREPARE array_expression(bigint) AS SELECT id FROM public.predicate_rows WHERE id = ANY(ARRAY[$1]);
PREPARE native_array_expression(bigint) AS SELECT id FROM public.predicate_reference WHERE id = ANY(ARRAY[$1]);
SELECT data_proxy.assert_prepared_predicate($predicate$EXECUTE array_expression(1)$predicate$);
DEALLOCATE array_expression;
DEALLOCATE native_array_expression;
\echo ok - ANY operators, text arrays and parameter-built arrays keep native results
RESET plan_cache_mode;

-- ==== Check: volatile functions and subscripts stay local =====================
-- random() has no fixed value, so a qual that uses it must run in PostgreSQL at the time of the row. An OR with a
-- volatile branch cannot be split, so the reader gets no predicate. An AND is split into conjuncts: the volatile
-- conjunct stays local and the exact one is still pushed. A subscript on a computed array is not a plain column,
-- so it stays local too.
SELECT data_proxy.assert_predicate_query($predicate$SELECT count(*) FROM public.predicate_rows WHERE id = 1 OR random() < 0$predicate$);
SELECT data_proxy.assert_predicate_query($predicate$SELECT count(*) FROM public.predicate_rows WHERE (id = 1 OR flag) AND random() < 2$predicate$);
SELECT data_proxy.assert_predicate_query($predicate$SELECT count(*) FROM public.predicate_rows WHERE random() >= 0 AND id = 1$predicate$);
SELECT data_proxy.assert_predicate_query($predicate$SELECT id FROM public.predicate_rows WHERE id = (ARRAY[id, 1])[1]$predicate$);
SELECT data_proxy.assert_predicate_query($predicate$SELECT id FROM public.predicate_rows WHERE (ARRAY[id, 1])[2] = 1$predicate$);
DO $$
DECLARE actual bigint[]; expected bigint[];
BEGIN
  SELECT array_agg(id ORDER BY id) INTO actual FROM public.predicate_rows WHERE (ARRAY[id, 1])[1] = 3 OR random() < 0;
  SELECT array_agg(id ORDER BY id) INTO expected FROM (VALUES (1::bigint), (2), (3), (NULL)) AS r(id) WHERE (ARRAY[id, 1])[1] = 3;
  IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION 'local qualification changed rows: % versus %', actual, expected; END IF;
END
$$;
\echo ok - random(), subscripts and exact conjuncts retain PostgreSQL semantics

DO $$ DECLARE condition text; BEGIN
  FOREACH condition IN ARRAY ARRAY['id = 7','id <> 7','id < 7','id <= 7','id > 7','id >= 7',
    'flag > false','flag IS NULL','id >= 3::integer','payload = ''one''',
    'id = ANY(ARRAY[]::bigint[])','id <> ALL(NULL::bigint[])',
    'id >= -9223372036854775808 AND flag IS NOT NULL AND id <= 9223372036854775807'] LOOP
    PERFORM data_proxy.assert_predicate_query('SELECT id FROM public.predicate_rows WHERE ' || condition);
  END LOOP;
END $$;
\echo ok - comparisons, NULL tests, array forms and int64 bounds preserve native results

-- ==== Cleanup =================================================================
DROP FOREIGN TABLE public.predicate_rows;
DROP FUNCTION data_proxy.assert_predicate_query(text), data_proxy.assert_prepared_predicate(text);
DROP FUNCTION backends.predicate_rows(jsonb);
DROP TABLE public.predicate_reference;
DROP SERVER proxy_predicates;
DROP EXTENSION pg_data_proxy;
\o
SELECT 'pg_data_proxy predicate requests passed';
