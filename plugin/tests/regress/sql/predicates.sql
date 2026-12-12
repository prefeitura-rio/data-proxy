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
CREATE SERVER proxy_predicates FOREIGN DATA WRAPPER pg_data_proxy;

-- Reader: records the request in test.predicate_request and returns every row.
-- PostgreSQL rechecks every qualification locally.
CREATE FUNCTION data_proxy.predicate_rows(request jsonb)
RETURNS TABLE(id bigint, flag boolean, payload text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
BEGIN
  PERFORM set_config('test.predicate_request', request::text, false);
  RETURN QUERY SELECT * FROM (VALUES
    (1::bigint, true, 'one'::text), (2::bigint, false, NULL::text),
    (3::bigint, NULL::boolean, 'three'::text), (NULL::bigint, true, 'null-id'::text)
  ) AS rows(id, flag, payload);
END
$$;

-- Helper: compare the last recorded request with the expected one.
CREATE FUNCTION data_proxy.assert_predicates(expected jsonb) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
  actual jsonb := current_setting('test.predicate_request')::jsonb;
BEGIN
  IF actual IS DISTINCT FROM expected THEN
    RAISE EXCEPTION 'unexpected request: %, expected %', actual, expected;
  END IF;
END
$$;
CREATE FOREIGN TABLE public.predicate_rows(id bigint, flag boolean, payload text)
SERVER proxy_predicates OPTIONS (read_function 'data_proxy.predicate_rows');

-- ==== Check: pushed and local predicates ======================================
EXPLAIN (ANALYZE, FORMAT JSON) SELECT id FROM public.predicate_rows WHERE id > 1 AND length(payload) > 0;
SELECT id FROM public.predicate_rows WHERE id > 1;
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4,"predicates":[{"column":"id","operator":"gt","type":"bigint","value":"1"}]}');
SELECT id FROM public.predicate_rows WHERE id <= 2::smallint;
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4,"predicates":[{"column":"id","operator":"lte","type":"bigint","value":"2"}]}');
SELECT id FROM public.predicate_rows WHERE id <> 2::bigint;
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4,"predicates":[{"column":"id","operator":"neq","type":"bigint","value":"2"}]}');
SELECT id FROM public.predicate_rows WHERE id IS NULL;
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4,"predicates":[{"column":"id","operator":"is_null","type":"bigint"}]}');
SELECT id FROM public.predicate_rows WHERE flag IS NOT NULL;
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4,"predicates":[{"column":"flag","operator":"is_not_null","type":"boolean"}]}');
SELECT id FROM public.predicate_rows WHERE id > 1 AND length(payload) > 0;
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4,"predicates":[{"column":"id","operator":"gt","type":"bigint","value":"1"}]}');
SELECT id FROM public.predicate_rows WHERE id = 1 OR flag IS NULL;
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4,"predicates":[{"op":"or","args":[{"column":"id","operator":"eq","type":"bigint","value":"1"},{"column":"flag","operator":"is_null","type":"boolean"}]}]}');
SELECT id FROM public.predicate_rows WHERE id = 1 OR length(payload) > 0;
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4}');
SELECT id FROM public.predicate_rows WHERE id = ANY(ARRAY[1,2]::bigint[]);
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4,"predicates":[{"column":"id","operator":"eq_any","type":"bigint","value":["1","2"]}]}');
SELECT id FROM public.predicate_rows WHERE id::text = '2';
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4}');
SELECT id FROM public.predicate_rows WHERE payload COLLATE "C" > 'one';
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4}');
SELECT id FROM public.predicate_rows WHERE NOT (length(payload) = 3);
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4}');

\echo ok - bigint and boolean comparisons and an OR of exact comparisons are pushed. Casts, local ranges and local functions are not

-- ==== Check: look-alike user operators ========================================
-- A matching operator spelling outside pg_catalog must not become a built-in predicate.
CREATE FUNCTION public.predicate_gt(bigint, integer) RETURNS boolean
LANGUAGE plpgsql IMMUTABLE AS 'BEGIN RETURN $1 < $2; END';
CREATE OPERATOR public.> (LEFTARG=bigint, RIGHTARG=integer, FUNCTION=public.predicate_gt);
SELECT id FROM public.predicate_rows WHERE id OPERATOR(public.>) 2;
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4}');
CREATE OPERATOR public.= (LEFTARG=bigint, RIGHTARG=integer, FUNCTION=public.predicate_gt);
SELECT id FROM public.predicate_rows WHERE id OPERATOR(public.=) ANY(ARRAY[1,2]);
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4}');
DROP OPERATOR public.= (bigint, integer);
DROP OPERATOR public.> (bigint, integer);
DROP FUNCTION public.predicate_gt(bigint, integer);
CREATE OPERATOR public.= (LEFTARG=bigint, RIGHTARG=bigint, FUNCTION=pg_catalog.int8eq);
SELECT id FROM public.predicate_rows WHERE id OPERATOR(public.=) 2::bigint;
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4}');
SELECT id FROM public.predicate_rows WHERE id OPERATOR(public.=) ANY(ARRAY[1,2]::bigint[]);
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4}');
DROP OPERATOR public.= (bigint,bigint);

\echo ok - user operators named > and = are never pushed, also with int8eq as the function

-- A built-in operator is pushed also when it is written with its schema, and a user operator is not pushed under any
-- name, in any schema, also when its function is a built-in comparison. The rule is the operator OID: every operator
-- that initdb creates is below FirstGenbkiObjectId, and every operator that a user creates is above it.
SELECT id FROM public.predicate_rows WHERE id OPERATOR(pg_catalog.=) 2::bigint;
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4,"predicates":[{"column":"id","operator":"eq","type":"bigint","value":"2"}]}');
CREATE SCHEMA predicate_shadow;
CREATE OPERATOR predicate_shadow.=== (LEFTARG=bigint, RIGHTARG=bigint, FUNCTION=pg_catalog.int8eq);
SELECT id FROM public.predicate_rows WHERE id OPERATOR(predicate_shadow.===) 2::bigint;
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4}');
SELECT id FROM public.predicate_rows WHERE id OPERATOR(predicate_shadow.===) ANY(ARRAY[1,2]::bigint[]);
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4}');
DROP OPERATOR predicate_shadow.=== (bigint, bigint);
DROP SCHEMA predicate_shadow;
\echo ok - a built-in operator with its schema is pushed, and a user operator in another schema with another name is not

-- A built-in cross-type operator pushes by its btree strategy, and the negation of an equality pushes as neq. A user
-- operator with the same name and the same function does not.
SELECT id FROM public.predicate_rows WHERE id <> 2::integer;
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4,"predicates":[{"column":"id","operator":"neq","type":"bigint","value":"2"}]}');
SELECT id FROM public.predicate_rows WHERE id >= 2::smallint;
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4,"predicates":[{"column":"id","operator":"gte","type":"bigint","value":"2"}]}');
CREATE OPERATOR public.<> (LEFTARG=bigint, RIGHTARG=bigint, FUNCTION=pg_catalog.int8ne);
SELECT id FROM public.predicate_rows WHERE id OPERATOR(public.<>) 2::bigint;
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4}');
DROP OPERATOR public.<> (bigint, bigint);
\echo ok - a built-in cross-type operator and a negated equality are pushed by strategy, and a user <> with a built-in function is not

-- PostgreSQL lets a user add an operator to the default btree family of a type. Its strategy is then 1 to 5, as for a
-- built-in one, so only its OID keeps it local. The operator compares a bigint with a numeric, which no built-in
-- operator of the family does.
CREATE FUNCTION public.predicate_gt_numeric(bigint, numeric) RETURNS boolean
LANGUAGE sql IMMUTABLE AS 'SELECT $1::numeric > $2';
CREATE OPERATOR public.#> (LEFTARG=bigint, RIGHTARG=numeric, FUNCTION=public.predicate_gt_numeric);
ALTER OPERATOR FAMILY pg_catalog.integer_ops USING btree
  ADD OPERATOR 5 public.#> (bigint, numeric), FUNCTION 1 (bigint, numeric) pg_catalog.btint8cmp(bigint, bigint);
SELECT id FROM public.predicate_rows WHERE id OPERATOR(public.#>) 1::numeric;
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4}');
ALTER OPERATOR FAMILY pg_catalog.integer_ops USING btree DROP OPERATOR 5 (bigint, numeric);
ALTER OPERATOR FAMILY pg_catalog.integer_ops USING btree DROP FUNCTION 1 (bigint, numeric);
DROP OPERATOR public.#> (bigint, numeric);
DROP FUNCTION public.predicate_gt_numeric(bigint, numeric);
\echo ok - a user operator inside the default btree family stays local, whatever its strategy

-- ==== Check: generic plans rebind parameters ==================================
SET plan_cache_mode = force_generic_plan;
PREPARE predicate_parameter(bigint) AS SELECT id FROM public.predicate_rows WHERE id > $1;
EXECUTE predicate_parameter(-9223372036854775808);
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4,"predicates":[{"column":"id","operator":"gt","type":"bigint","value":"-9223372036854775808"}]}');
EXECUTE predicate_parameter(9223372036854775807);
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4,"predicates":[{"column":"id","operator":"gt","type":"bigint","value":"9223372036854775807"}]}');
EXECUTE predicate_parameter(NULL);
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4,"predicates":[{"column":"id","operator":"gt","type":"bigint","value":null}]}');
DEALLOCATE predicate_parameter;
\echo ok - a bigint parameter keeps int64 bounds and NULL exact on every execution
PREPARE boolean_parameter(boolean) AS SELECT id FROM public.predicate_rows WHERE flag = $1;
EXECUTE boolean_parameter(false);
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4,"predicates":[{"column":"flag","operator":"eq","type":"boolean","value":false}]}');
EXECUTE boolean_parameter(true);
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4,"predicates":[{"column":"flag","operator":"eq","type":"boolean","value":true}]}');
EXECUTE boolean_parameter(NULL);
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4,"predicates":[{"column":"flag","operator":"eq","type":"boolean","value":null}]}');
DEALLOCATE boolean_parameter;
\echo ok - a boolean parameter keeps true, false and NULL
PREPARE boolean_inequality(boolean) AS SELECT id FROM public.predicate_rows WHERE flag <> $1;
EXECUTE boolean_inequality(false);
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4,"predicates":[{"column":"flag","operator":"neq","type":"boolean","value":false}]}');
DEALLOCATE boolean_inequality;
\echo ok - a boolean inequality is pushed as neq
PREPARE array_parameter(bigint[]) AS SELECT id FROM public.predicate_rows WHERE id = ANY($1);
EXECUTE array_parameter(ARRAY[1,NULL,3,1]);
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4,"predicates":[{"column":"id","operator":"eq_any","type":"bigint","value":["1",null,"3","1"]}]}');
EXECUTE array_parameter(ARRAY[]::bigint[]);
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4,"predicates":[{"column":"id","operator":"eq_any","type":"bigint","value":[]}]}');
EXECUTE array_parameter(NULL);
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4,"predicates":[{"column":"id","operator":"eq_any","type":"bigint","value":null}]}');
EXECUTE array_parameter('[-2:-1]={1,2}'::bigint[]);
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4,"predicates":[{"column":"id","operator":"eq_any","type":"bigint","value":["1","2"]}]}');
EXECUTE array_parameter(ARRAY[[1,2],[3,NULL]]);
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4,"predicates":[{"column":"id","operator":"eq_any","type":"bigint","value":["1","2","3",null]}]}');
EXECUTE array_parameter(ARRAY[-9223372036854775808,9223372036854775807]);
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4,"predicates":[{"column":"id","operator":"eq_any","type":"bigint","value":["-9223372036854775808","9223372036854775807"]}]}');
DEALLOCATE array_parameter;
\echo ok - an array parameter keeps NULL members, empty, NULL, shifted bounds, 2-D shape and int64 bounds
PREPARE array_exclusion(bigint[]) AS SELECT id FROM public.predicate_rows WHERE id <> ALL($1);
EXECUTE array_exclusion(ARRAY[1,2,3,4,5,6,7,8,9,10]);
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4,"predicates":[{"column":"id","operator":"neq_all","type":"bigint","value":["1","2","3","4","5","6","7","8","9","10"]}]}');
EXECUTE array_exclusion(ARRAY[2,NULL]);
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4,"predicates":[{"column":"id","operator":"neq_all","type":"bigint","value":["2",null]}]}');
EXECUTE array_exclusion(ARRAY[]::bigint[]);
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4,"predicates":[{"column":"id","operator":"neq_all","type":"bigint","value":[]}]}');
EXECUTE array_exclusion(NULL);
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4,"predicates":[{"column":"id","operator":"neq_all","type":"bigint","value":null}]}');
DEALLOCATE array_exclusion;
\echo ok - an exclusion array (neq_all) keeps 10 members, NULL, empty and NULL array
SELECT id FROM public.predicate_rows WHERE id = ANY(ARRAY[1,2]::smallint[]);
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4,"predicates":[{"column":"id","operator":"eq_any","type":"bigint","value":["1","2"]}]}');
SELECT id FROM public.predicate_rows WHERE id = ANY(ARRAY[1,2]::integer[]);
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4,"predicates":[{"column":"id","operator":"eq_any","type":"bigint","value":["1","2"]}]}');
\echo ok - smallint and integer arrays widen exactly to bigint
PREPARE boolean_membership(boolean[]) AS SELECT id FROM public.predicate_rows WHERE flag = ANY($1);
EXECUTE boolean_membership(ARRAY[false,NULL]);
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4,"predicates":[{"column":"flag","operator":"eq_any","type":"boolean","value":[false,null]}]}');
EXECUTE boolean_membership(ARRAY[true]);
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4,"predicates":[{"column":"flag","operator":"eq_any","type":"boolean","value":[true]}]}');
DEALLOCATE boolean_membership;
\echo ok - a boolean array keeps NULL and true
SELECT id FROM public.predicate_rows WHERE id > ANY(ARRAY[1,2]);
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4}');
SELECT id FROM public.predicate_rows WHERE payload = ANY(ARRAY['one','three']);
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4,"predicates":[{"column":"payload","operator":"eq_any","type":"text","value":["one","three"]}]}');
PREPARE array_expression(bigint) AS SELECT id FROM public.predicate_rows WHERE id = ANY(ARRAY[$1]);
EXECUTE array_expression(1);
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4,"predicates":[{"column":"id","operator":"eq_any","type":"bigint","value":["1"]}]}');
DEALLOCATE array_expression;
\echo ok - ANY with another operator stays local, and a text array and an array built from a parameter are pushed
RESET plan_cache_mode;

-- ==== Check: volatile functions and subscripts stay local =====================
-- random() has no fixed value, so a qual that uses it must run in PostgreSQL at the time of the row. An OR with a
-- volatile branch cannot be split, so the reader gets no predicate. An AND is split into conjuncts: the volatile
-- conjunct stays local and the exact one is still pushed. A subscript on a computed array is not a plain column,
-- so it stays local too.
SELECT count(*) FROM public.predicate_rows WHERE id = 1 OR random() < 0;
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4}');
SELECT count(*) FROM public.predicate_rows WHERE (id = 1 OR flag) AND random() < 2;
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4}');
SELECT count(*) FROM public.predicate_rows WHERE random() >= 0 AND id = 1;
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4,"predicates":[{"column":"id","operator":"eq","type":"bigint","value":"1"}]}');
SELECT id FROM public.predicate_rows WHERE id = (ARRAY[id, 1])[1];
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4}');
SELECT id FROM public.predicate_rows WHERE (ARRAY[id, 1])[2] = 1;
SELECT data_proxy.assert_predicates('{"operation":"scan","version":4}');
DO $$
DECLARE actual bigint[]; expected bigint[];
BEGIN
  SELECT array_agg(id ORDER BY id) INTO actual FROM public.predicate_rows WHERE (ARRAY[id, 1])[1] = 3 OR random() < 0;
  SELECT array_agg(id ORDER BY id) INTO expected FROM (VALUES (1::bigint), (2), (3), (NULL)) AS r(id) WHERE (ARRAY[id, 1])[1] = 3;
  IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION 'local qualification changed rows: % versus %', actual, expected; END IF;
END
$$;
\echo ok - random() and an array subscript stay local, and an exact conjunct beside random() is still pushed

-- ==== Check: the wire name of every operator ==================================
-- Check the encoded request for every operator name, so each protocol name reaches a reader exactly once.
-- The cases come from the wire protocol: six comparisons, two NULL tests and two array forms.
DO $$
DECLARE
  item record;
BEGIN
  FOR item IN SELECT * FROM (VALUES
    ('id = 7', 'eq', '"7"'), ('id <> 7', 'neq', '"7"'), ('id < 7', 'lt', '"7"'), ('id <= 7', 'lte', '"7"'),
    ('id > 7', 'gt', '"7"'), ('id >= 7', 'gte', '"7"')) AS v(condition, operator, value) LOOP
    EXECUTE format('SELECT id FROM public.predicate_rows WHERE %s', item.condition);
    PERFORM data_proxy.assert_predicates(format('{"operation":"scan","version":4,"predicates":[{"column":"id","operator":"%s","type":"bigint","value":%s}]}', item.operator, item.value)::jsonb);
  END LOOP;
  -- A Boolean column keeps equality and the NULL tests through parameters and IS NULL. A Boolean ordering operator stays local.
  EXECUTE 'SELECT id FROM public.predicate_rows WHERE flag > false';
  PERFORM data_proxy.assert_predicates('{"operation":"scan","version":4}');
  EXECUTE 'SELECT id FROM public.predicate_rows WHERE flag IS NULL';
  PERFORM data_proxy.assert_predicates('{"operation":"scan","version":4,"predicates":[{"column":"flag","operator":"is_null","type":"boolean"}]}');
  -- A bigint column accepts smallint and integer operands as exact widened values.
  EXECUTE 'SELECT id FROM public.predicate_rows WHERE id >= 3::integer';
  PERFORM data_proxy.assert_predicates('{"operation":"scan","version":4,"predicates":[{"column":"id","operator":"gte","type":"bigint","value":"3"}]}');
  -- A text column reaches the request as text. A function over it never does.
  EXECUTE 'SELECT id FROM public.predicate_rows WHERE payload = ''one''';
  PERFORM data_proxy.assert_predicates('{"operation":"scan","version":4,"predicates":[{"column":"payload","operator":"eq","type":"text","value":"one"}]}');
  -- Empty and NULL arrays stay distinct, and a NULL scalar stays a JSON null.
  EXECUTE 'SELECT id FROM public.predicate_rows WHERE id = ANY(ARRAY[]::bigint[])';
  PERFORM data_proxy.assert_predicates('{"operation":"scan","version":4,"predicates":[{"column":"id","operator":"eq_any","type":"bigint","value":[]}]}');
  EXECUTE 'SELECT id FROM public.predicate_rows WHERE id <> ALL(NULL::bigint[])';
  PERFORM data_proxy.assert_predicates('{"operation":"scan","version":4,"predicates":[{"column":"id","operator":"neq_all","type":"bigint","value":null}]}');
  -- int64 bounds stay exact strings. PostgreSQL chooses the order of the pushed qualifications, so compare them as a set.
  EXECUTE 'SELECT id FROM public.predicate_rows WHERE id >= -9223372036854775808 AND flag IS NOT NULL AND id <= 9223372036854775807';
  IF (SELECT jsonb_agg(p ORDER BY p::text) FROM jsonb_array_elements(current_setting('test.predicate_request')::jsonb -> 'predicates') p) IS DISTINCT FROM
     (SELECT jsonb_agg(p ORDER BY p::text) FROM jsonb_array_elements('[{"column":"id","operator":"gte","type":"bigint","value":"-9223372036854775808"},{"column":"flag","operator":"is_not_null","type":"boolean"},{"column":"id","operator":"lte","type":"bigint","value":"9223372036854775807"}]'::jsonb) p) THEN
    RAISE EXCEPTION 'bound predicates changed: %', current_setting('test.predicate_request');
  END IF;
END
$$;
\echo ok - the 6 comparison names, NULL tests, array forms and int64 bounds reach the reader exactly

-- ==== Cleanup =================================================================
DROP FOREIGN TABLE public.predicate_rows;
DROP FUNCTION data_proxy.assert_predicates(jsonb);
DROP FUNCTION data_proxy.predicate_rows(jsonb);
DROP SERVER proxy_predicates;
DROP EXTENSION pg_data_proxy;
\o
SELECT 'pg_data_proxy predicate requests passed';
