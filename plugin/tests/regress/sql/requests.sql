\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages = warning;

-- Compare private SQL rendering with PostgreSQL's full three-valued truth table.
CREATE FUNCTION plugin_test.truth(packet jsonb, expected_condition text) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
  condition text := data_proxy.scan_predicates(packet,'{"id":"bigint","flag":"boolean"}');
  source text := '(VALUES (''-9223372036854775808''::BIGINT,true),(''9223372036854775807''::BIGINT,false),(1::BIGINT,true),(2,false),(3,NULL),(NULL,true),(NULL,NULL)) AS rows(id,flag)';
  actual jsonb := '[]'::jsonb; expected jsonb; item record;
BEGIN
  FOR item IN EXECUTE format('SELECT r[''id'']::bigint AS id,r[''flag'']::boolean AS flag,r[''truth'']::boolean AS truth FROM duckdb.query(%L) r',
    'SELECT id,flag,' || condition || ' AS truth FROM ' || source || ' ORDER BY id NULLS LAST,flag NULLS LAST') LOOP
    actual := actual || jsonb_build_array(jsonb_build_array(item.id,item.flag,item.truth));
  END LOOP;
  EXECUTE 'SELECT jsonb_agg(jsonb_build_array(id,flag,truth)) FROM (SELECT id,flag,' || expected_condition || ' AS truth FROM ' || source || ' ORDER BY id NULLS LAST,flag NULLS LAST) r' INTO expected;
  IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION 'truth mismatch: % -> % versus %',packet,actual,expected; END IF;
END
$$;
DO $$
DECLARE example record; packet jsonb;
BEGIN
  FOR example IN SELECT * FROM (VALUES
    ('id','bigint','eq','"2"'::jsonb,'id=2'),
    ('id','bigint','neq','"2"','id<>2'),
    ('id','bigint','lt','"2"','id<2'),
    ('id','bigint','lte','"2"','id<=2'),
    ('id','bigint','gt','"2"','id>2'),
    ('id','bigint','gte','"2"','id>=2'),
    ('id','bigint','eq','null','id=NULL'),
    ('flag','boolean','eq','false','flag=false'),
    ('flag','boolean','neq','true','flag<>true'),
    ('flag','boolean','eq','null','flag=NULL'),
    ('id','bigint','eq_any','["1","3","1"]','id=ANY(ARRAY[1,3,1]::bigint[])'),
    ('id','bigint','eq_any','["2",null]','id=ANY(ARRAY[2,NULL]::bigint[])'),
    ('id','bigint','neq_all','["2",null]','id<>ALL(ARRAY[2,NULL]::bigint[])'),
    ('id','bigint','eq_any','[null]','id=ANY(ARRAY[NULL]::bigint[])'),
    ('id','bigint','neq_all','[null]','id<>ALL(ARRAY[NULL]::bigint[])'),
    ('id','bigint','eq_any','[]','id=ANY(ARRAY[]::bigint[])'),
    ('id','bigint','neq_all','[]','id<>ALL(ARRAY[]::bigint[])'),
    ('id','bigint','eq_any','null','id=ANY(NULL::bigint[])'),
    ('id','bigint','neq_all','null','id<>ALL(NULL::bigint[])'),
    ('id','bigint','eq_any','["-9223372036854775808","9223372036854775807"]','id=ANY(ARRAY[''-9223372036854775808''::bigint,''9223372036854775807''::bigint])'),
    ('id','bigint','neq_all','["-9223372036854775808","9223372036854775807"]','id<>ALL(ARRAY[''-9223372036854775808''::bigint,''9223372036854775807''::bigint])'),
    ('flag','boolean','eq_any','[false,null]','flag=ANY(ARRAY[false,NULL])'),
    ('flag','boolean','neq_all','[false,null]','flag<>ALL(ARRAY[false,NULL])'),
    ('flag','boolean','eq_any','[]','flag=ANY(ARRAY[]::boolean[])'),
    ('flag','boolean','neq_all','[]','flag<>ALL(ARRAY[]::boolean[])'),
    ('flag','boolean','eq_any','null','flag=ANY(NULL::boolean[])'),
    ('flag','boolean','neq_all','null','flag<>ALL(NULL::boolean[])')
  ) AS cases(column_name,kind,operator,value,condition) LOOP
    packet := jsonb_build_object('operation','scan','predicates',jsonb_build_array(jsonb_build_object(
      'column',example.column_name,'type',example.kind,'operator',example.operator,'value',example.value)));
    PERFORM plugin_test.truth(packet,example.condition);
  END LOOP;
END
$$;

-- Reject malformed requests before any data execution or SQL interpolation.
DO $$
DECLARE packet jsonb;
BEGIN
  FOR packet IN SELECT value FROM jsonb_array_elements($json$[
    null,[],{}, {"operation":"aggregate"},{"operation":"scan","sql":"SELECT 1"},
    {"operation":"scan","predicates":null},{"operation":"scan","predicates":{}},{"operation":"scan","predicates":[null]},
    {"operation":"scan","predicates":[{"column":"other","type":"bigint","operator":"eq","value":"1"}]},
    {"operation":"scan","predicates":[{"column":"id","type":"bigint","operator":"eq);SELECT 1","value":"1"}]},
    {"operation":"scan","predicates":[{"column":"id","type":"numeric","operator":"eq","value":"1"}]},
    {"operation":"scan","predicates":[{"column":"id","type":"bigint","operator":"eq","value":"1;SELECT 1"}]},
    {"operation":"scan","predicates":[{"column":"id","type":"bigint","operator":"eq","value":"9223372036854775808"}]},
    {"operation":"scan","predicates":[{"column":"id","type":"bigint","operator":"eq","value":1.5}]},
    {"operation":"scan","predicates":[{"column":"id","type":"bigint","operator":"eq"}]},
    {"operation":"scan","predicates":[{"column":"flag","type":"boolean","operator":"gt","value":true}]},
    {"operation":"scan","predicates":[{"column":"flag","type":"boolean","operator":"eq","value":"true"}]},
    {"operation":"scan","predicates":[{"column":"id","type":"bigint","operator":"eq_any","value":"2"}]},
    {"operation":"scan","predicates":[{"column":"id","type":"bigint","operator":"eq_any","value":[2]}]},
    {"operation":"scan","predicates":[{"column":"id","type":"bigint","operator":"eq_any","value":[false]}]},
    {"operation":"scan","predicates":[{"column":"id","type":"bigint","operator":"eq_any","value":[["2"]]}]},
    {"operation":"scan","predicates":[{"column":"id","type":"bigint","operator":"eq_any","value":[{}]}]},
    {"operation":"scan","predicates":[{"column":"id","type":"bigint","operator":"neq_all","value":["9223372036854775808"]}]},
    {"operation":"scan","predicates":[{"column":"id","type":"bigint","operator":"neq_all","value":["2);SELECT 1"]}]},
    {"operation":"scan","predicates":[{"column":"flag","type":"boolean","operator":"eq_any","value":["false"]}]}
  ]$json$::jsonb) LOOP
    PERFORM plugin_test.error(format('SELECT data_proxy.scan_predicates(%L::jsonb,''{"id":"bigint","flag":"boolean"}'')',packet),'22023');
  END LOOP;
END
$$;

-- A mismatched source representation retains local filtering rather than losing rows.
DO $$
DECLARE kind jsonb; operator text; packet jsonb;
BEGIN
  FOREACH kind IN ARRAY ARRAY['null'::jsonb,'"boolean"'::jsonb] LOOP
    FOREACH operator IN ARRAY ARRAY['eq','eq_any','neq_all'] LOOP
      packet := jsonb_build_object('operation','scan','predicates',jsonb_build_array(jsonb_build_object(
        'column','id','type','bigint','operator',operator,'value',CASE WHEN operator='eq' THEN '"2"'::jsonb ELSE '["2"]'::jsonb END)));
      IF data_proxy.scan_predicates(packet,jsonb_build_object('id',kind)) IS NOT NULL THEN
        RAISE EXCEPTION 'source mismatch did not retain local filtering';
      END IF;
    END LOOP;
  END LOOP;
END
$$;

-- Ordering must reject invalid keys instead of silently returning unsorted rows.
DO $$
DECLARE packet jsonb;
BEGIN
  FOR packet IN SELECT value FROM jsonb_array_elements($json$[
    {"order_by":null},{"order_by":[]},{"order_by":[null]},
    {"order_by":[{"column":"other","type":"bigint","direction":"asc","nulls":"last"}]},
    {"order_by":[{"column":"id","type":"text","direction":"asc","nulls":"last"}]},
    {"order_by":[{"column":"id","type":"date","direction":"asc","nulls":"last"}]},
    {"order_by":[{"column":"id","type":"bigint","direction":"asc"}]},
    {"order_by":[{"column":"id","type":"bigint","direction":"asc","nulls":"last","sql":"TRUE"}]},
    {"order_by":[{"column":"id","type":"bigint","direction":"ASC","nulls":"last"}]},
    {"order_by":[{"column":"id);SELECT 1","type":"bigint","direction":"asc","nulls":"last"}]},
    {"order_by":[{"column":"id","type":"bigint","direction":"asc;SELECT 1","nulls":"last"}]},
    {"order_by":[{"column":"id","type":"bigint","direction":"asc","nulls":"last;SELECT 1"}]}
  ]$json$::jsonb) LOOP
    PERFORM plugin_test.error(format('SELECT data_proxy.scan_order(%L::jsonb,''{"id":"bigint"}'')',packet),'22023');
  END LOOP;
END
$$;
-- Trusted ordering capabilities must match exactly, including NULL metadata.
DO $$
DECLARE capability jsonb; packet jsonb := '{"operation":"scan","order_by":[{"column":"id","type":"bigint","direction":"asc","nulls":"last"}]}';
BEGIN
  FOREACH capability IN ARRAY ARRAY['null'::jsonb,'"boolean"'::jsonb,'"text"'::jsonb] LOOP
    PERFORM plugin_test.error(format('SELECT data_proxy.scan_order(%L::jsonb,%L::jsonb)',packet,jsonb_build_object('id',capability)),'22023');
  END LOOP;
END
$$;

-- Identifier quoting and key precedence survive the SQL-to-DuckDB boundary.
DO $$
DECLARE tail text; item record; ids bigint[] := ARRAY[]::bigint[];
BEGIN
  tail := data_proxy.scan_order(
    '{"operation":"scan","order_by":[{"column":"flag","type":"boolean","direction":"desc","nulls":"last"},{"column":"odd''name","type":"bigint","direction":"asc","nulls":"first"}]}',
    '{"flag":"boolean","odd''name":"bigint"}');
  FOR item IN EXECUTE format('SELECT r[''id'']::bigint AS id FROM duckdb.query(%L) r',
    'SELECT "odd''name" AS id FROM (VALUES (3,true),(1,true),(2,false),(NULL,true)) AS rows("odd''name",flag) ' || tail) LOOP
    ids := array_append(ids,item.id);
  END LOOP;
  IF ids IS DISTINCT FROM ARRAY[NULL,1,3,2]::bigint[] THEN RAISE EXCEPTION 'quoted ordering changed: %',ids; END IF;
END
$$;
DROP FUNCTION plugin_test.truth(jsonb,text);
\o
SELECT 'pg_data_proxy request contracts passed';
