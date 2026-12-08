\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages = warning;
CREATE EXTENSION pg_data_proxy;
CREATE SERVER proxy_predicates FOREIGN DATA WRAPPER pg_data_proxy;

-- Observe the request contract while PostgreSQL rechecks the complete rowset.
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

-- Assert the externally visible planner-to-reader request.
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
EXPLAIN (ANALYZE, FORMAT JSON) SELECT id FROM public.predicate_rows WHERE id > 1 AND length(payload) > 0;
SELECT id FROM public.predicate_rows WHERE id > 1;
SELECT data_proxy.assert_predicates('{"operation":"scan","predicates":[{"column":"id","operator":"gt","type":"bigint","value":"1"}]}');
SELECT id FROM public.predicate_rows WHERE id <= 2::smallint;
SELECT data_proxy.assert_predicates('{"operation":"scan","predicates":[{"column":"id","operator":"lte","type":"bigint","value":"2"}]}');
SELECT id FROM public.predicate_rows WHERE id <> 2::bigint;
SELECT data_proxy.assert_predicates('{"operation":"scan","predicates":[{"column":"id","operator":"neq","type":"bigint","value":"2"}]}');
SELECT id FROM public.predicate_rows WHERE id IS NULL;
SELECT data_proxy.assert_predicates('{"operation":"scan","predicates":[{"column":"id","operator":"is_null","type":"bigint"}]}');
SELECT id FROM public.predicate_rows WHERE flag IS NOT NULL;
SELECT data_proxy.assert_predicates('{"operation":"scan","predicates":[{"column":"flag","operator":"is_not_null","type":"boolean"}]}');
SELECT id FROM public.predicate_rows WHERE id > 1 AND length(payload) > 0;
SELECT data_proxy.assert_predicates('{"operation":"scan","predicates":[{"column":"id","operator":"gt","type":"bigint","value":"1"}]}');
SELECT id FROM public.predicate_rows WHERE id = 1 OR flag IS NULL;
SELECT data_proxy.assert_predicates('{"operation":"scan"}');
SELECT id FROM public.predicate_rows WHERE id = ANY(ARRAY[1,2]::bigint[]);
SELECT data_proxy.assert_predicates('{"operation":"scan","predicates":[{"column":"id","operator":"eq_any","type":"bigint","value":["1","2"]}]}');
SELECT id FROM public.predicate_rows WHERE id::text = '2';
SELECT data_proxy.assert_predicates('{"operation":"scan"}');
SELECT id FROM public.predicate_rows WHERE payload COLLATE "C" > 'one';
SELECT data_proxy.assert_predicates('{"operation":"scan"}');
SELECT id FROM public.predicate_rows WHERE NOT (length(payload) = 3);
SELECT data_proxy.assert_predicates('{"operation":"scan"}');

-- A matching operator spelling outside pg_catalog must not become a built-in predicate.
CREATE FUNCTION public.predicate_gt(bigint, integer) RETURNS boolean
LANGUAGE plpgsql IMMUTABLE AS 'BEGIN RETURN $1 < $2; END';
CREATE OPERATOR public.> (LEFTARG=bigint, RIGHTARG=integer, FUNCTION=public.predicate_gt);
SELECT id FROM public.predicate_rows WHERE id OPERATOR(public.>) 2;
SELECT data_proxy.assert_predicates('{"operation":"scan"}');
CREATE OPERATOR public.= (LEFTARG=bigint, RIGHTARG=integer, FUNCTION=public.predicate_gt);
SELECT id FROM public.predicate_rows WHERE id OPERATOR(public.=) ANY(ARRAY[1,2]);
SELECT data_proxy.assert_predicates('{"operation":"scan"}');
DROP OPERATOR public.= (bigint, integer);
DROP OPERATOR public.> (bigint, integer);
DROP FUNCTION public.predicate_gt(bigint, integer);
CREATE OPERATOR public.= (LEFTARG=bigint, RIGHTARG=bigint, FUNCTION=pg_catalog.int8eq);
SELECT id FROM public.predicate_rows WHERE id OPERATOR(public.=) 2::bigint;
SELECT data_proxy.assert_predicates('{"operation":"scan"}');
SELECT id FROM public.predicate_rows WHERE id OPERATOR(public.=) ANY(ARRAY[1,2]::bigint[]);
SELECT data_proxy.assert_predicates('{"operation":"scan"}');
DROP OPERATOR public.= (bigint,bigint);

SET plan_cache_mode = force_generic_plan;
PREPARE predicate_parameter(bigint) AS SELECT id FROM public.predicate_rows WHERE id > $1;
EXECUTE predicate_parameter(-9223372036854775808);
SELECT data_proxy.assert_predicates('{"operation":"scan","predicates":[{"column":"id","operator":"gt","type":"bigint","value":"-9223372036854775808"}]}');
EXECUTE predicate_parameter(9223372036854775807);
SELECT data_proxy.assert_predicates('{"operation":"scan","predicates":[{"column":"id","operator":"gt","type":"bigint","value":"9223372036854775807"}]}');
EXECUTE predicate_parameter(NULL);
SELECT data_proxy.assert_predicates('{"operation":"scan","predicates":[{"column":"id","operator":"gt","type":"bigint","value":null}]}');
DEALLOCATE predicate_parameter;
PREPARE boolean_parameter(boolean) AS SELECT id FROM public.predicate_rows WHERE flag = $1;
EXECUTE boolean_parameter(false);
SELECT data_proxy.assert_predicates('{"operation":"scan","predicates":[{"column":"flag","operator":"eq","type":"boolean","value":false}]}');
EXECUTE boolean_parameter(true);
SELECT data_proxy.assert_predicates('{"operation":"scan","predicates":[{"column":"flag","operator":"eq","type":"boolean","value":true}]}');
EXECUTE boolean_parameter(NULL);
SELECT data_proxy.assert_predicates('{"operation":"scan","predicates":[{"column":"flag","operator":"eq","type":"boolean","value":null}]}');
DEALLOCATE boolean_parameter;
PREPARE boolean_inequality(boolean) AS SELECT id FROM public.predicate_rows WHERE flag <> $1;
EXECUTE boolean_inequality(false);
SELECT data_proxy.assert_predicates('{"operation":"scan","predicates":[{"column":"flag","operator":"neq","type":"boolean","value":false}]}');
DEALLOCATE boolean_inequality;
PREPARE array_parameter(bigint[]) AS SELECT id FROM public.predicate_rows WHERE id = ANY($1);
EXECUTE array_parameter(ARRAY[1,NULL,3,1]);
SELECT data_proxy.assert_predicates('{"operation":"scan","predicates":[{"column":"id","operator":"eq_any","type":"bigint","value":["1",null,"3","1"]}]}');
EXECUTE array_parameter(ARRAY[]::bigint[]);
SELECT data_proxy.assert_predicates('{"operation":"scan","predicates":[{"column":"id","operator":"eq_any","type":"bigint","value":[]}]}');
EXECUTE array_parameter(NULL);
SELECT data_proxy.assert_predicates('{"operation":"scan","predicates":[{"column":"id","operator":"eq_any","type":"bigint","value":null}]}');
EXECUTE array_parameter('[-2:-1]={1,2}'::bigint[]);
SELECT data_proxy.assert_predicates('{"operation":"scan","predicates":[{"column":"id","operator":"eq_any","type":"bigint","value":["1","2"]}]}');
EXECUTE array_parameter(ARRAY[[1,2],[3,NULL]]);
SELECT data_proxy.assert_predicates('{"operation":"scan","predicates":[{"column":"id","operator":"eq_any","type":"bigint","value":["1","2","3",null]}]}');
EXECUTE array_parameter(ARRAY[-9223372036854775808,9223372036854775807]);
SELECT data_proxy.assert_predicates('{"operation":"scan","predicates":[{"column":"id","operator":"eq_any","type":"bigint","value":["-9223372036854775808","9223372036854775807"]}]}');
DEALLOCATE array_parameter;
PREPARE array_exclusion(bigint[]) AS SELECT id FROM public.predicate_rows WHERE id <> ALL($1);
EXECUTE array_exclusion(ARRAY[1,2,3,4,5,6,7,8,9,10]);
SELECT data_proxy.assert_predicates('{"operation":"scan","predicates":[{"column":"id","operator":"neq_all","type":"bigint","value":["1","2","3","4","5","6","7","8","9","10"]}]}');
EXECUTE array_exclusion(ARRAY[2,NULL]);
SELECT data_proxy.assert_predicates('{"operation":"scan","predicates":[{"column":"id","operator":"neq_all","type":"bigint","value":["2",null]}]}');
EXECUTE array_exclusion(ARRAY[]::bigint[]);
SELECT data_proxy.assert_predicates('{"operation":"scan","predicates":[{"column":"id","operator":"neq_all","type":"bigint","value":[]}]}');
EXECUTE array_exclusion(NULL);
SELECT data_proxy.assert_predicates('{"operation":"scan","predicates":[{"column":"id","operator":"neq_all","type":"bigint","value":null}]}');
DEALLOCATE array_exclusion;
SELECT id FROM public.predicate_rows WHERE id = ANY(ARRAY[1,2]::smallint[]);
SELECT data_proxy.assert_predicates('{"operation":"scan","predicates":[{"column":"id","operator":"eq_any","type":"bigint","value":["1","2"]}]}');
SELECT id FROM public.predicate_rows WHERE id = ANY(ARRAY[1,2]::integer[]);
SELECT data_proxy.assert_predicates('{"operation":"scan","predicates":[{"column":"id","operator":"eq_any","type":"bigint","value":["1","2"]}]}');
PREPARE boolean_membership(boolean[]) AS SELECT id FROM public.predicate_rows WHERE flag = ANY($1);
EXECUTE boolean_membership(ARRAY[false,NULL]);
SELECT data_proxy.assert_predicates('{"operation":"scan","predicates":[{"column":"flag","operator":"eq_any","type":"boolean","value":[false,null]}]}');
EXECUTE boolean_membership(ARRAY[true]);
SELECT data_proxy.assert_predicates('{"operation":"scan","predicates":[{"column":"flag","operator":"eq_any","type":"boolean","value":[true]}]}');
DEALLOCATE boolean_membership;
SELECT id FROM public.predicate_rows WHERE id > ANY(ARRAY[1,2]);
SELECT data_proxy.assert_predicates('{"operation":"scan"}');
SELECT id FROM public.predicate_rows WHERE payload = ANY(ARRAY['one','three']);
SELECT data_proxy.assert_predicates('{"operation":"scan"}');
PREPARE array_expression(bigint) AS SELECT id FROM public.predicate_rows WHERE id = ANY(ARRAY[$1]);
EXECUTE array_expression(1);
SELECT data_proxy.assert_predicates('{"operation":"scan"}');
DEALLOCATE array_expression;
RESET plan_cache_mode;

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
    PERFORM data_proxy.assert_predicates(format('{"operation":"scan","predicates":[{"column":"id","operator":"%s","type":"bigint","value":%s}]}', item.operator, item.value)::jsonb);
  END LOOP;
  -- A Boolean column keeps equality and the NULL tests through parameters and IS NULL. A Boolean ordering operator stays local.
  EXECUTE 'SELECT id FROM public.predicate_rows WHERE flag > false';
  PERFORM data_proxy.assert_predicates('{"operation":"scan"}');
  EXECUTE 'SELECT id FROM public.predicate_rows WHERE flag IS NULL';
  PERFORM data_proxy.assert_predicates('{"operation":"scan","predicates":[{"column":"flag","operator":"is_null","type":"boolean"}]}');
  -- A bigint column accepts smallint and integer operands as exact widened values.
  EXECUTE 'SELECT id FROM public.predicate_rows WHERE id >= 3::integer';
  PERFORM data_proxy.assert_predicates('{"operation":"scan","predicates":[{"column":"id","operator":"gte","type":"bigint","value":"3"}]}');
  -- A column that is not bigint or boolean never reaches the request.
  EXECUTE 'SELECT id FROM public.predicate_rows WHERE payload = ''one''';
  PERFORM data_proxy.assert_predicates('{"operation":"scan"}');
  -- Empty and NULL arrays stay distinct, and a NULL scalar stays a JSON null.
  EXECUTE 'SELECT id FROM public.predicate_rows WHERE id = ANY(ARRAY[]::bigint[])';
  PERFORM data_proxy.assert_predicates('{"operation":"scan","predicates":[{"column":"id","operator":"eq_any","type":"bigint","value":[]}]}');
  EXECUTE 'SELECT id FROM public.predicate_rows WHERE id <> ALL(NULL::bigint[])';
  PERFORM data_proxy.assert_predicates('{"operation":"scan","predicates":[{"column":"id","operator":"neq_all","type":"bigint","value":null}]}');
  -- int64 bounds stay exact strings. PostgreSQL chooses the order of the pushed qualifications, so compare them as a set.
  EXECUTE 'SELECT id FROM public.predicate_rows WHERE id >= -9223372036854775808 AND flag IS NOT NULL AND id <= 9223372036854775807';
  IF (SELECT jsonb_agg(p ORDER BY p::text) FROM jsonb_array_elements(current_setting('test.predicate_request')::jsonb -> 'predicates') p) IS DISTINCT FROM
     (SELECT jsonb_agg(p ORDER BY p::text) FROM jsonb_array_elements('[{"column":"id","operator":"gte","type":"bigint","value":"-9223372036854775808"},{"column":"flag","operator":"is_not_null","type":"boolean"},{"column":"id","operator":"lte","type":"bigint","value":"9223372036854775807"}]'::jsonb) p) THEN
    RAISE EXCEPTION 'bound predicates changed: %', current_setting('test.predicate_request');
  END IF;
END
$$;
DROP FOREIGN TABLE public.predicate_rows;
DROP FUNCTION data_proxy.assert_predicates(jsonb);
DROP FUNCTION data_proxy.predicate_rows(jsonb);
DROP SERVER proxy_predicates;
DROP EXTENSION pg_data_proxy;
\o
SELECT 'pg_data_proxy predicate requests passed';
