\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on

-- =============================================================================
-- requests: the private SQL rendering of scan predicates and ordering.
--
-- Proves:
--   * plugin_reference.scan_predicates renders 27 predicate forms (comparisons, NULL values,
--     eq_any and neq_all with NULL, empty and int64 members) to DuckDB SQL whose
--     three-valued result equals PostgreSQL's, over 7 rows with NULL and the int64 limits.
--   * 25 malformed predicate packets raise 22023 before any SQL runs: wrong operation,
--     unknown column or operator, injected text, a wrong type or shape, int64 overflow.
--   * A source whose column type differs from the packet returns NULL, so PostgreSQL
--     filters locally and no row is lost.
--   * plugin_reference.scan_order raises 22023 for 12 invalid ordering packets and for a
--     capability that does not match exactly.
--   * A quoted column name and the key order survive the trip to DuckDB.
--
-- Needs:  the application fixture (functions plugin_reference.scan_predicates and scan_order).
-- Output: each `ok - ...` line in expected/requests.out is one passed group of checks.
-- =============================================================================

-- Silence query output. \echo labels still print, because \echo ignores \o.
\o /dev/null
SET client_min_messages = warning;

-- ==== Check: predicate rendering equals PostgreSQL ============================
-- Helper: render a packet to DuckDB SQL and compare its result for 7 rows with PostgreSQL.
CREATE FUNCTION plugin_test.truth(packet jsonb, expected_condition text) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
  condition text := plugin_reference.scan_predicates(packet,'{"id":"bigint","flag":"boolean"}');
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
    packet := jsonb_build_object('operation', 'scan', 'version', 3,'predicates',jsonb_build_array(jsonb_build_object(
      'column',example.column_name,'type',example.kind,'operator',example.operator,'value',example.value)));
    PERFORM plugin_test.truth(packet,example.condition);
  END LOOP;
END
$$;
\echo ok - 27 predicate forms have the same three-valued result in DuckDB and PostgreSQL


-- ==== Check: uuid predicates equal PostgreSQL =================================
-- The reader renders a uuid packet to DuckDB SQL. The result must equal PostgreSQL for each packet.
CREATE FUNCTION plugin_test.uuid_truth(packet jsonb, expected_condition text) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
  condition text := plugin_reference.scan_predicates(packet,'{"id":"uuid"}');
  source text := '(VALUES (NULL::UUID),(''00000000-0000-0000-0000-000000000000''::UUID),(''00000000-0000-0000-0000-000000000001''::UUID),(''a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11''::UUID),
  (''ffffffff-ffff-ffff-ffff-ffffffffffff''::UUID)) AS rows(id)';
  actual text[]; expected text[];
BEGIN
  EXECUTE format('SELECT array_agg(r[''id'']::text ORDER BY r[''id'']::text NULLS LAST) FROM duckdb.query(%L) r',
    'SELECT CAST(id AS VARCHAR) AS id FROM ' || source || ' WHERE ' || condition) INTO actual;
  EXECUTE 'SELECT array_agg(id::text ORDER BY id::text NULLS LAST) FROM ' || source || ' WHERE ' || expected_condition INTO expected;
  IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION 'uuid truth mismatch: % -> % versus %',packet,actual,expected; END IF;
END
$$;
DO $$
DECLARE example record;
BEGIN
  FOR example IN SELECT * FROM (VALUES
    ('eq','"a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11"'::jsonb,'id=''a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11''::uuid'),
    ('neq','"00000000-0000-0000-0000-000000000000"','id<>''00000000-0000-0000-0000-000000000000''::uuid'),
    ('eq','null','id=NULL::uuid'),
    ('eq_any','["00000000-0000-0000-0000-000000000001",null]','id=ANY(ARRAY[''00000000-0000-0000-0000-000000000001''::uuid,NULL])'),
    ('neq_all','["00000000-0000-0000-0000-000000000001",null]','id<>ALL(ARRAY[''00000000-0000-0000-0000-000000000001''::uuid,NULL])'),
    ('eq_any','[]','id=ANY(ARRAY[]::uuid[])'),
    ('neq_all','[]','id<>ALL(ARRAY[]::uuid[])'),
    ('eq_any','null','id=ANY(NULL::uuid[])'),
    ('eq','"ffffffff-ffff-ffff-ffff-ffffffffffff"','id=''ffffffff-ffff-ffff-ffff-ffffffffffff''::uuid')
  ) AS cases(operator,value,condition) LOOP
    PERFORM plugin_test.uuid_truth(jsonb_build_object('operation', 'scan', 'version', 3,'predicates',jsonb_build_array(jsonb_build_object(
      'column','id','type','uuid','operator',example.operator,'value',example.value))),example.condition);
  END LOOP;
END
$$;
\echo ok - 9 uuid predicate forms have the same three-valued result in DuckDB and PostgreSQL

-- A uuid packet that is not canonical lowercase, or uses a range operator, is rejected.
DO $$
DECLARE packet jsonb;
BEGIN
  FOR packet IN SELECT value FROM jsonb_array_elements($json$[
    {"operation":"scan","version":3,"predicates":[{"column":"id","type":"uuid","operator":"eq","value":"A0EEBC99-9C0B-4EF8-BB6D-6BB9BD380A11"}]},
    {"operation":"scan","version":3,"predicates":[{"column":"id","type":"uuid","operator":"eq","value":"a0eebc999c0b4ef8bb6d6bb9bd380a11"}]},
    {"operation":"scan","version":3,"predicates":[{"column":"id","type":"uuid","operator":"eq","value":"a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a1"}]},
    {"operation":"scan","version":3,"predicates":[{"column":"id","type":"uuid","operator":"eq","value":"a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11'');SELECT 1"}]},
    {"operation":"scan","version":3,"predicates":[{"column":"id","type":"uuid","operator":"eq","value":7}]},
    {"operation":"scan","version":3,"predicates":[{"column":"id","type":"uuid","operator":"gt","value":"a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11"}]},
    {"operation":"scan","version":3,"predicates":[{"column":"id","type":"uuid","operator":"eq_any","value":["not-a-uuid"]}]}
  ]$json$::jsonb) LOOP
    PERFORM plugin_test.error(format('SELECT plugin_reference.scan_predicates(%L::jsonb,''{"id":"uuid"}'')',packet),'22023');
  END LOOP;
END
$$;
\echo ok - 7 malformed uuid packets raise 22023

-- ==== Check: temporal predicates equal PostgreSQL =============================
-- The reader renders a date, timestamp or timestamptz packet to DuckDB SQL. Each result must equal PostgreSQL,
-- and a timestamptz literal carries its own Z, so the session zone must not change the result.
CREATE FUNCTION plugin_test.temporal_truth(kind text, packet jsonb, expected_condition text) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
  condition text := plugin_reference.scan_predicates(packet, jsonb_build_object('v', kind));
  source text := CASE kind
    WHEN 'date' THEN $s$(VALUES (NULL::DATE),('1970-01-01'::DATE),('2024-02-29'::DATE),('2026-03-08'::DATE),('9999-12-31'::DATE)) AS rows(v)$s$
    WHEN 'timestamp' THEN $s$(VALUES (NULL::TIMESTAMP),('1970-01-01 00:00:00'::TIMESTAMP),('2026-01-01 00:00:00.123456'::TIMESTAMP),('2026-03-08 02:30:00'::TIMESTAMP),
  ('9999-12-31 23:59:59.999999'::TIMESTAMP)) AS rows(v)$s$
    ELSE $s$(VALUES (NULL::TIMESTAMPTZ),('1970-01-01 00:00:00+00'::TIMESTAMPTZ),('2026-03-08 06:59:59.999999+00'::TIMESTAMPTZ),('2026-03-08 07:00:00+00'::TIMESTAMPTZ),
  ('2026-11-01 06:30:00+00'::TIMESTAMPTZ)) AS rows(v)$s$
  END;
  engine_format text := CASE kind WHEN 'date' THEN '%Y-%m-%d' ELSE '%Y-%m-%dT%H:%M:%S.%f' END;
  native_format text := CASE kind WHEN 'date' THEN 'YYYY-MM-DD' ELSE 'YYYY-MM-DD"T"HH24:MI:SS.US' END;
  native_source text := replace(replace(replace(source, '::DATE', '::date'), '::TIMESTAMPTZ', '::timestamptz'), '::TIMESTAMP', '::timestamp');
  actual text[]; expected text[];
BEGIN
  EXECUTE format('SELECT array_agg(r[''v'']::text ORDER BY r[''v'']::text) FROM duckdb.query(%L) r',
    format('SELECT strftime(v%s, %L) AS v FROM %s WHERE %s', CASE kind WHEN 'timestamptz' THEN ' AT TIME ZONE ''UTC''' ELSE '' END, engine_format, source, condition)) INTO actual;
  EXECUTE format('SELECT array_agg(to_char(v%s, %L) ORDER BY to_char(v%s, %L)) FROM %s WHERE %s',
    CASE kind WHEN 'timestamptz' THEN ' AT TIME ZONE ''UTC''' ELSE '' END, native_format,
    CASE kind WHEN 'timestamptz' THEN ' AT TIME ZONE ''UTC''' ELSE '' END, native_format, native_source, expected_condition) INTO expected;
  IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION 'temporal truth mismatch: % % -> % versus %', kind, packet, actual, expected; END IF;
END
$$;
DO $$
DECLARE example record; zone text;
BEGIN
  FOREACH zone IN ARRAY ARRAY['UTC', 'America/Sao_Paulo', 'America/New_York'] LOOP
    PERFORM set_config('TimeZone', zone, true);
    FOR example IN SELECT * FROM (VALUES
      ('date', 'eq', '"2024-02-29"'::jsonb, $c$v = '2024-02-29'::date$c$),
      ('date', 'neq', '"1970-01-01"', $c$v <> '1970-01-01'::date$c$),
      ('date', 'gte', '"2026-03-08"', $c$v >= '2026-03-08'::date$c$),
      ('date', 'eq_any', '["9999-12-31",null]', $c$v = ANY(ARRAY['9999-12-31'::date, NULL])$c$),
      ('timestamp', 'eq', '"2026-01-01T00:00:00.123456"', $c$v = '2026-01-01 00:00:00.123456'::timestamp$c$),
      ('timestamp', 'lt', '"2026-03-08T02:30:00.000000"', $c$v < '2026-03-08 02:30:00'::timestamp$c$),
      ('timestamp', 'lte', '"9999-12-31T23:59:59.999999"', $c$v <= '9999-12-31 23:59:59.999999'::timestamp$c$),
      ('timestamptz', 'gt', '"2026-03-08T06:59:59.999999Z"', $c$v > '2026-03-08 06:59:59.999999+00'::timestamptz$c$),
      ('timestamptz', 'eq', '"2026-11-01T06:30:00.000000Z"', $c$v = '2026-11-01 06:30:00+00'::timestamptz$c$),
      ('timestamptz', 'neq_all', '["1970-01-01T00:00:00.000000Z",null]', $c$v <> ALL(ARRAY['1970-01-01 00:00:00+00'::timestamptz, NULL])$c$)
    ) AS cases(kind, operator, value, condition) LOOP
      PERFORM plugin_test.temporal_truth(example.kind, jsonb_build_object('operation', 'scan', 'version', 3, 'predicates', jsonb_build_array(jsonb_build_object(
        'column', 'v', 'type', example.kind, 'operator', example.operator, 'value', example.value))), example.condition);
    END LOOP;
  END LOOP;
END
$$;
\echo ok - 10 date, timestamp and timestamptz predicate forms have the same result in DuckDB and PostgreSQL under three zones

-- A temporal packet in the wrong form, or with an operator that the type does not take, is rejected.
DO $$
DECLARE packet jsonb; spec record;
BEGIN
  FOR spec IN SELECT * FROM (VALUES
    ('date', '{"operation":"scan","version":3,"predicates":[{"column":"v","type":"date","operator":"eq","value":"2026-3-8"}]}'),
    ('date', '{"operation":"scan","version":3,"predicates":[{"column":"v","type":"date","operator":"eq","value":"2026-02-30"}]}'),
    ('date', '{"operation":"scan","version":3,"predicates":[{"column":"v","type":"date","operator":"eq","value":"infinity"}]}'),
    ('date', '{"operation":"scan","version":3,"predicates":[{"column":"v","type":"date","operator":"eq","value":20260308}]}'),
    ('timestamp', '{"operation":"scan","version":3,"predicates":[{"column":"v","type":"timestamp","operator":"eq","value":"2026-03-08T02:30:00.000000Z"}]}'),
    ('timestamp', '{"operation":"scan","version":3,"predicates":[{"column":"v","type":"timestamp","operator":"eq","value":"2026-03-08T25:30:00.000000"}]}'),
    ('timestamptz', '{"operation":"scan","version":3,"predicates":[{"column":"v","type":"timestamptz","operator":"eq","value":"2026-03-08T02:30:00.000000"}]}'),
    ('timestamptz', '{"operation":"scan","version":3,"predicates":[{"column":"v","type":"timestamptz","operator":"eq_any","value":["not a time"]}]}')
  ) AS cases(kind, text) LOOP
    packet := spec.text::jsonb;
    PERFORM plugin_test.error(format('SELECT plugin_reference.scan_predicates(%L::jsonb, jsonb_build_object(''v'', %L))', packet, spec.kind), '22023');
  END LOOP;
END
$$;
\echo ok - 8 malformed temporal packets raise 22023

-- ==== Check: the request version ==============================================
-- Each reader entry point rejects a request without version 3, and names both versions. The plugin and the readers
-- deploy separately, so a mismatch must fail at once and say why.
DO $$
DECLARE
  reader record;
  spec record;
  accepted integer;
BEGIN
  FOR reader IN SELECT * FROM (VALUES
    ('scan_predicates', 'scan', '{"id":"bigint"}'),
    ('scan_order', 'scan', '{"id":"bigint"}'),
    ('scan_aggregate', 'aggregate', '{"id":"bigint"}')
  ) AS readers(name, operation, columns) LOOP
    FOR spec IN SELECT * FROM (VALUES
      ('no version', ''::text, 'got none, expected 3 or 4'),
      ('version 0', ',"version":0', 'got 0, expected 3 or 4'),
      ('version 1, the first protocol', ',"version":1', 'got 1, expected 3 or 4'),
      ('version 2, the tree protocol', ',"version":2', 'got 2, expected 3 or 4'),
      ('version 5', ',"version":5', 'got 5, expected 3 or 4'),
      ('version as a string', ',"version":"3"', 'got "3", expected 3 or 4'),
      ('version null', ',"version":null', 'got null, expected 3 or 4'),
      ('version 3.5 as a decimal', ',"version":3.5', 'got 3.5, expected 3 or 4')
    ) AS specs(label, field, message) LOOP
      PERFORM plugin_test.error(format('SELECT * FROM plugin_reference.%I(%L::jsonb, %L::jsonb)', reader.name,
        '{"operation":"' || reader.operation || '"' || spec.field
          || CASE reader.operation WHEN 'aggregate' THEN ',"group_by":[],"aggregates":[{"function":"count"}]' ELSE '' END || '}',
        reader.columns), '22023', spec.message);
    END LOOP;
    FOREACH accepted IN ARRAY ARRAY[3, 4] LOOP
      EXECUTE format('SELECT * FROM plugin_reference.%I(%L::jsonb, %L::jsonb)', reader.name,
        '{"operation":"' || reader.operation || '","version":' || accepted
          || CASE reader.operation WHEN 'aggregate' THEN ',"group_by":[],"aggregates":[{"function":"count"}]' ELSE '' END || '}',
        reader.columns);
    END LOOP;
  END LOOP;
END
$$;
\echo ok - scan_predicates, scan_order and scan_aggregate reject a missing, wrong or non-integer version with 22023 and name both versions, and accept versions 3 and 4

-- ==== Check: malformed predicate packets ======================================
-- Reject malformed requests before any data execution or SQL interpolation.
DO $$
DECLARE packet jsonb;
BEGIN
  FOR packet IN SELECT value FROM jsonb_array_elements($json$[
    null,[],{}, {"operation":"aggregate","version":3},{"operation":"scan","version":3,"sql":"SELECT 1"},
    {"operation":"scan","version":3,"predicates":null},{"operation":"scan","version":3,"predicates":{}},{"operation":"scan","version":3,"predicates":[null]},
    {"operation":"scan","version":3,"predicates":[{"column":"other","type":"bigint","operator":"eq","value":"1"}]},
    {"operation":"scan","version":3,"predicates":[{"column":"id","type":"bigint","operator":"eq);SELECT 1","value":"1"}]},
    {"operation":"scan","version":3,"predicates":[{"column":"id","type":"double precision","operator":"eq","value":"1"}]},
    {"operation":"scan","version":3,"predicates":[{"column":"id","type":"bigint","operator":"eq","value":"1;SELECT 1"}]},
    {"operation":"scan","version":3,"predicates":[{"column":"id","type":"bigint","operator":"eq","value":"9223372036854775808"}]},
    {"operation":"scan","version":3,"predicates":[{"column":"id","type":"bigint","operator":"eq","value":1.5}]},
    {"operation":"scan","version":3,"predicates":[{"column":"id","type":"bigint","operator":"eq"}]},
    {"operation":"scan","version":3,"predicates":[{"column":"flag","type":"boolean","operator":"gt","value":true}]},
    {"operation":"scan","version":3,"predicates":[{"column":"flag","type":"boolean","operator":"eq","value":"true"}]},
    {"operation":"scan","version":3,"predicates":[{"column":"id","type":"bigint","operator":"eq_any","value":"2"}]},
    {"operation":"scan","version":3,"predicates":[{"column":"id","type":"bigint","operator":"eq_any","value":[2]}]},
    {"operation":"scan","version":3,"predicates":[{"column":"id","type":"bigint","operator":"eq_any","value":[false]}]},
    {"operation":"scan","version":3,"predicates":[{"column":"id","type":"bigint","operator":"eq_any","value":[["2"]]}]},
    {"operation":"scan","version":3,"predicates":[{"column":"id","type":"bigint","operator":"eq_any","value":[{}]}]},
    {"operation":"scan","version":3,"predicates":[{"column":"id","type":"bigint","operator":"neq_all","value":["9223372036854775808"]}]},
    {"operation":"scan","version":3,"predicates":[{"column":"id","type":"bigint","operator":"neq_all","value":["2);SELECT 1"]}]},
    {"operation":"scan","version":3,"predicates":[{"column":"flag","type":"boolean","operator":"eq_any","value":["false"]}]}
  ]$json$::jsonb) LOOP
    PERFORM plugin_test.error(format('SELECT plugin_reference.scan_predicates(%L::jsonb,''{"id":"bigint","flag":"boolean"}'')',packet),'22023');
  END LOOP;
END
$$;
\echo ok - 25 malformed predicate packets raise 22023
-- A text value of 256 bytes or more, a non-string value, and a numeric that is not plain decimal text of 18 digits or less.
DO $$
DECLARE item record; bad int := 0;
BEGIN
  FOR item IN SELECT * FROM (VALUES
    ('text', '{"operation":"scan","version":3,"predicates":[{"column":"v","type":"text","operator":"eq","value":"' || repeat('x', 256) || '"}]}'),
    ('text', '{"operation":"scan","version":3,"predicates":[{"column":"v","type":"text","operator":"eq","value":1}]}'),
    ('text', '{"operation":"scan","version":3,"predicates":[{"column":"v","type":"text","operator":"eq_any","value":["a",true]}]}'),
    ('numeric', '{"operation":"scan","version":3,"predicates":[{"column":"v","type":"numeric","operator":"eq","value":"1e5"}]}'),
    ('numeric', '{"operation":"scan","version":3,"predicates":[{"column":"v","type":"numeric","operator":"eq","value":"NaN"}]}'),
    ('numeric', '{"operation":"scan","version":3,"predicates":[{"column":"v","type":"numeric","operator":"eq","value":"1;SELECT 1"}]}'),
    ('numeric', '{"operation":"scan","version":3,"predicates":[{"column":"v","type":"numeric","operator":"eq","value":"1234567890123456789"}]}'),
    ('numeric', '{"operation":"scan","version":3,"predicates":[{"column":"v","type":"numeric","operator":"eq","value":1}]}'),
    ('numeric', '{"operation":"scan","version":3,"predicates":[{"column":"v","type":"numeric","operator":"eq","value":" 1"}]}')
  ) AS t(kind, packet) LOOP
    PERFORM plugin_test.error(format('SELECT plugin_reference.scan_predicates(%L::jsonb,%L::jsonb)', item.packet::jsonb,
      jsonb_build_object('v', item.kind)), '22023');
    bad := bad + 1;
  END LOOP;
  IF bad <> 9 THEN RAISE EXCEPTION 'expected 9 packets, ran %', bad; END IF;
END
$$;
\echo ok - 9 malformed text and numeric packets raise 22023
-- The rendered text and numeric predicates give the same rows in DuckDB and PostgreSQL. The values hold a quote, a backslash,
-- a trailing space, an accent and a NULL. The numeric values keep their scale.
CREATE FUNCTION plugin_test.text_truth(kind text, packet jsonb, expected_condition text) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
  condition text := plugin_reference.scan_predicates(packet, jsonb_build_object('v', kind));
  source text := CASE kind
    WHEN 'text' THEN '(VALUES (NULL::VARCHAR),(''''),(''a''),(''a ''),(''it''''s''),(''back\slash''),(''é''),(''B'')) AS rows(v)'
    ELSE '(VALUES (NULL::DECIMAL(18,4)),(0::DECIMAL(18,4)),(1.5::DECIMAL(18,4)),(-12.0001::DECIMAL(18,4)),(99999999999999.9999::DECIMAL(18,4))) AS rows(v)' END;
  native_source text := replace(replace(replace(source, 'NULL::VARCHAR', 'NULL::text'), 'NULL::DECIMAL(18,4)', 'NULL::numeric(18,4)'),
    '::DECIMAL(18,4)', '::numeric(18,4)');
  actual text[]; expected text[];
BEGIN
  EXECUTE format('SELECT array_agg(r[''v'']::text ORDER BY r[''v'']::text COLLATE "C" NULLS LAST) FROM duckdb.query(%L) r',
    'SELECT CAST(v AS VARCHAR) AS v FROM ' || source || ' WHERE ' || condition) INTO actual;
  EXECUTE 'SELECT array_agg(v::text ORDER BY v::text COLLATE "C" NULLS LAST) FROM ' || native_source || ' WHERE ' || expected_condition INTO expected;
  IF actual IS DISTINCT FROM expected THEN
    RAISE EXCEPTION 'packet % rendered % gives % but PostgreSQL gives %', packet, condition, actual, expected;
  END IF;
END
$$;
SELECT plugin_test.text_truth('text', '{"operation":"scan","version":3,"predicates":[{"column":"v","type":"text","operator":"eq","value":"a "}]}', 'v = ''a ''');
SELECT plugin_test.text_truth('text', '{"operation":"scan","version":3,"predicates":[{"column":"v","type":"text","operator":"eq","value":"it''s"}]}', 'v = ''it''''s''');
SELECT plugin_test.text_truth('text', '{"operation":"scan","version":3,"predicates":[{"column":"v","type":"text","operator":"eq","value":"back\\slash"}]}', 'v = ''back\slash''');
SELECT plugin_test.text_truth('text', '{"operation":"scan","version":3,"predicates":[{"column":"v","type":"text","operator":"neq","value":""}]}', 'v <> ''''');
SELECT plugin_test.text_truth('text', '{"operation":"scan","version":3,"predicates":[{"column":"v","type":"text","operator":"eq_any","value":["a",null,"é"]}]}', 'v IN (''a'', NULL, ''é'')');
SELECT plugin_test.text_truth('text', '{"operation":"scan","version":3,"predicates":[{"column":"v","type":"text","operator":"neq_all","value":["a",null]}]}', 'v NOT IN (''a'', NULL)');
SELECT plugin_test.text_truth('text', '{"operation":"scan","version":3,"predicates":[{"column":"v","type":"text","operator":"is_null"}]}', 'v IS NULL');
SELECT plugin_test.text_truth('text', '{"operation":"scan","version":3,"predicates":[{"column":"v","type":"text","operator":"gt","value":"B"}]}', 'v COLLATE "C" > ''B''');
SELECT plugin_test.text_truth('numeric', '{"operation":"scan","version":3,"predicates":[{"column":"v","type":"numeric","operator":"eq","value":"1.5"}]}', 'v = 1.5');
SELECT plugin_test.text_truth('numeric', '{"operation":"scan","version":3,"predicates":[{"column":"v","type":"numeric","operator":"lt","value":"-12.0001"}]}', 'v < -12.0001');
SELECT plugin_test.text_truth('numeric', '{"operation":"scan","version":3,"predicates":[{"column":"v","type":"numeric","operator":"gte","value":"99999999999999.9999"}]}', 'v >= 99999999999999.9999');
SELECT plugin_test.text_truth('numeric', '{"operation":"scan","version":3,"predicates":[{"column":"v","type":"numeric","operator":"eq_any","value":["0.0000","-12.0001",null]}]}',
  'v IN (0, -12.0001, NULL)');
SELECT plugin_test.text_truth('numeric', '{"operation":"scan","version":3,"predicates":[{"column":"v","type":"numeric","operator":"neq","value":"1.5"}]}', 'v <> 1.5');
DROP FUNCTION plugin_test.text_truth(text, jsonb, text);
\echo ok - 13 text and numeric predicates have the same result in DuckDB and PostgreSQL


-- ==== Check: a source type mismatch ===========================================
-- A mismatched source representation retains local filtering rather than losing rows.
DO $$
DECLARE kind jsonb; operator text; packet jsonb;
BEGIN
  FOREACH kind IN ARRAY ARRAY['null'::jsonb,'"boolean"'::jsonb] LOOP
    FOREACH operator IN ARRAY ARRAY['eq','eq_any','neq_all'] LOOP
      packet := jsonb_build_object('operation', 'scan', 'version', 3,'predicates',jsonb_build_array(jsonb_build_object(
        'column','id','type','bigint','operator',operator,'value',CASE WHEN operator='eq' THEN '"2"'::jsonb ELSE '["2"]'::jsonb END)));
      IF plugin_reference.scan_predicates(packet,jsonb_build_object('id',kind)) IS NOT NULL THEN
        RAISE EXCEPTION 'source mismatch did not retain local filtering';
      END IF;
    END LOOP;
  END LOOP;
END
$$;
\echo ok - a source with a NULL or boolean type for a bigint column returns no predicate, so PostgreSQL filters

-- ==== Check: predicate trees equal PostgreSQL in three-valued logic ===========
-- Each tree renders to DuckDB SQL, and the truth value of every one of the 7 rows must equal the PostgreSQL value. The rows hold
-- NULL in each column, so NOT over NULL and an OR with a NULL branch both run.
DO $$
DECLARE example record; leaf jsonb;
BEGIN
  FOR example IN SELECT * FROM (VALUES
    ('OR of two comparisons', '{"op":"or","args":[{"column":"id","operator":"eq","type":"bigint","value":"1"},{"column":"flag","operator":"is_null","type":"boolean"}]}', '(id=1) OR (flag IS NULL)'),
    ('AND of two comparisons', '{"op":"and","args":[{"column":"id","operator":"gt","type":"bigint","value":"1"},{"column":"flag","operator":"eq","type":"boolean","value":false}]}',
  '(id>1) AND (flag=false)'),
    ('NOT over a comparison', '{"op":"not","args":[{"column":"id","operator":"eq","type":"bigint","value":"1"}]}', 'NOT (id=1)'),
    ('NOT over a NULL test', '{"op":"not","args":[{"column":"flag","operator":"is_null","type":"boolean"}]}', 'NOT (flag IS NULL)'),
    ('NOT over an OR with a NULL branch',
  '{
  "op": "not",
  "args": [
    {
      "op": "or",
      "args": [
        {
          "column": "id",
          "operator": "eq",
          "type": "bigint",
          "value": "2"
        },
        {
          "column": "flag",
          "operator": "eq",
          "type": "boolean",
          "value": true
        }
      ]
    }
  ]
}',
  'NOT ((id=2) OR (flag=true))'),
    ('OR with a NULL branch', '{"op":"or","args":[{"column":"id","operator":"eq","type":"bigint","value":"3"},{"column":"flag","operator":"eq","type":"boolean","value":true}]}',
  '(id=3) OR (flag=true)'),
    ('AND with a NULL branch', '{"op":"and","args":[{"column":"id","operator":"gte","type":"bigint","value":"1"},{"column":"flag","operator":"eq","type":"boolean","value":true}]}',
  '(id>=1) AND (flag=true)'),
    ('AND inside OR inside NOT',
  '{
  "op": "not",
  "args": [
    {
      "op": "or",
      "args": [
        {
          "column": "id",
          "operator": "lt",
          "type": "bigint",
          "value": "2"
        },
        {
          "op": "and",
          "args": [
            {
              "column": "flag",
              "operator": "is_null",
              "type": "boolean"
            },
            {
              "column": "id",
              "operator": "eq",
              "type": "bigint",
              "value": "3"
            }
          ]
        }
      ]
    }
  ]
}', 'NOT ((id<2) OR ((flag IS NULL) AND (id=3)))'),
    ('three-way OR', '{
  "op": "or",
  "args": [
    {
      "column": "id",
      "operator": "eq",
      "type": "bigint",
      "value": "1"
    },
    {
      "column": "id",
      "operator": "eq",
      "type": "bigint",
      "value": "2"
    },
    {
      "column": "flag",
      "operator": "is_null",
      "type": "boolean"
    }
  ]
}', '(id=1) OR (id=2) OR (flag IS NULL)'),
    ('IS DISTINCT FROM a value', '{"column":"id","operator":"distinct","type":"bigint","value":"1"}', 'id IS DISTINCT FROM 1'),
    ('IS DISTINCT FROM NULL', '{"column":"id","operator":"distinct","type":"bigint","value":null}', 'id IS DISTINCT FROM NULL'),
    ('NOT of IS DISTINCT FROM NULL', '{"op":"not","args":[{"column":"flag","operator":"distinct","type":"boolean","value":null}]}', 'NOT (flag IS DISTINCT FROM NULL)'),
    ('IS DISTINCT FROM a Boolean', '{"column":"flag","operator":"distinct","type":"boolean","value":true}', 'flag IS DISTINCT FROM true'),
    ('OR of an IN list with a NULL and a NOT IN',
  '{
  "op": "or",
  "args": [
    {
      "column": "id",
      "operator": "eq_any",
      "type": "bigint",
      "value": [
        "1",
        null
      ]
    },
    {
      "column": "id",
      "operator": "neq_all",
      "type": "bigint",
      "value": [
        "2",
        "3"
      ]
    }
  ]
}',
  '(id IN (1, NULL)) OR (id NOT IN (2, 3))'),
    ('NOT over an empty IN list', '{"op":"not","args":[{"column":"id","operator":"eq_any","type":"bigint","value":[]}]}', 'NOT (id IN (SELECT 1 WHERE false))')
  ) AS t(label, packet, expected_condition) LOOP
    PERFORM plugin_test.truth(jsonb_build_object('operation', 'scan', 'version', 3, 'predicates', jsonb_build_array(example.packet::jsonb)),
      example.expected_condition);
  END LOOP;
END
$$;
\echo ok - 15 predicate trees have the same three-valued result in DuckDB and PostgreSQL

-- A tree with one comparison of another source type drops the whole top-level node, never one branch.
DO $$
DECLARE
  packet jsonb := '{
  "operation": "scan",
  "version": 3,
  "predicates": [
    {
      "op": "or",
      "args": [
        {
          "column": "id",
          "operator": "eq",
          "type": "bigint",
          "value": "1"
        },
        {
          "column": "flag",
          "operator": "is_null",
          "type": "boolean"
        }
      ]
    },
    {
      "column": "id",
      "operator": "gt",
      "type": "bigint",
      "value": "1"
    }
  ]
}';
  exact text := plugin_reference.scan_predicates(packet, '{"id":"bigint","flag":"boolean"}');
  dropped text := plugin_reference.scan_predicates(packet, '{"id":"bigint","flag":"text"}');
BEGIN
  IF exact !~ ' OR ' OR exact !~ 'flag" IS NULL' THEN RAISE EXCEPTION 'an exact tree was not rendered whole: %', exact; END IF;
  IF dropped ~ 'OR' OR dropped ~ 'flag' THEN RAISE EXCEPTION 'a tree with a mismatched leaf kept a branch: %', dropped; END IF;
  IF dropped IS DISTINCT FROM '("id" > ''1''::BIGINT)' THEN RAISE EXCEPTION 'the exact term beside a dropped tree changed: %', dropped; END IF;
  IF plugin_reference.scan_predicates(packet, '{"id":"text","flag":"text"}') IS NOT NULL THEN
    RAISE EXCEPTION 'every term dropped but a condition was rendered';
  END IF;
END
$$;
\echo ok - a tree with one mismatched leaf drops the whole node and keeps the other terms

-- ==== Check: 300 generated trees select the same rows in DuckDB and PostgreSQL ==
-- This is the gate against row loss. Each tree is built twice from the same seed: as a request packet and as the matching SQL.
-- The reader renders the packet to DuckDB SQL, and the rows that DuckDB selects must equal the rows that PostgreSQL selects.
-- The same seed builds the same trees. A failing seed prints the tree.
CREATE FUNCTION plugin_test.gen_leaf(seed int, n int, path text) RETURNS record
LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
  leaves jsonb[] := ARRAY[
    '{"column":"id","operator":"eq","type":"bigint","value":"1"}', '{"column":"id","operator":"neq","type":"bigint","value":"2"}',
    '{"column":"id","operator":"lt","type":"bigint","value":"2"}', '{"column":"id","operator":"gte","type":"bigint","value":"2"}',
    '{"column":"id","operator":"is_null","type":"bigint"}', '{"column":"id","operator":"is_not_null","type":"bigint"}',
    '{"column":"id","operator":"distinct","type":"bigint","value":"1"}', '{"column":"id","operator":"distinct","type":"bigint","value":null}',
    '{"column":"id","operator":"eq_any","type":"bigint","value":["1",null]}', '{"column":"id","operator":"neq_all","type":"bigint","value":["2","3"]}',
    '{"column":"flag","operator":"eq","type":"boolean","value":true}', '{"column":"flag","operator":"is_null","type":"boolean"}',
    '{"column":"flag","operator":"is_not_null","type":"boolean"}', '{"column":"flag","operator":"distinct","type":"boolean","value":false}',
    '{"column":"label","operator":"eq","type":"text","value":"a"}', '{"column":"label","operator":"neq","type":"text","value":"b"}',
    '{"column":"label","operator":"is_null","type":"text"}', '{"column":"label","operator":"distinct","type":"text","value":"a"}',
    '{"column":"label","operator":"eq_any","type":"text","value":["a",null]}', '{"column":"label","operator":"eq","type":"text","value":""}'];
  sql text[] := ARRAY[
    'id = 1', 'id <> 2', 'id < 2', 'id >= 2', 'id IS NULL', 'id IS NOT NULL', 'id IS DISTINCT FROM 1', 'id IS DISTINCT FROM NULL',
    'id IN (1, NULL)', 'id NOT IN (2, 3)', 'flag = true', 'flag IS NULL', 'flag IS NOT NULL', 'flag IS DISTINCT FROM false',
    'label = ''a''', 'label <> ''b''', 'label IS NULL', 'label IS DISTINCT FROM ''a''', 'label IN (''a'', NULL)', 'label = '''''];
  pick int := 1 + abs(hashtext(format('%s:%s:%s:l', seed, n, path))) % cardinality(leaves);
BEGIN
  RETURN (leaves[pick], sql[pick]);
END
$$;
CREATE FUNCTION plugin_test.gen_tree(seed int, n int, path text, depth int) RETURNS record
LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
  kind int := abs(hashtext(format('%s:%s:%s:k', seed, n, path))) % 5;
  left_ record; right_ record; leaf record;
BEGIN
  IF depth = 0 OR kind = 0 THEN
    SELECT * INTO leaf FROM plugin_test.gen_leaf(seed, n, path) AS t(packet jsonb, condition text);
    RETURN (leaf.packet, leaf.condition);
  END IF;
  SELECT * INTO left_ FROM plugin_test.gen_tree(seed, n, path || 'l', depth - 1) AS t(packet jsonb, condition text);
  IF kind = 1 THEN
    RETURN (jsonb_build_object('op', 'not', 'args', jsonb_build_array(left_.packet)), format('NOT (%s)', left_.condition));
  END IF;
  SELECT * INTO right_ FROM plugin_test.gen_tree(seed, n, path || 'r', depth - 1) AS t(packet jsonb, condition text);
  RETURN (jsonb_build_object('op', CASE WHEN kind = 2 THEN 'and' ELSE 'or' END, 'args', jsonb_build_array(left_.packet, right_.packet)),
    format('(%s %s %s)', left_.condition, CASE WHEN kind = 2 THEN 'AND' ELSE 'OR' END, right_.condition));
END
$$;
CREATE FUNCTION plugin_test.gen_truth(packet jsonb, expected_condition text) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
  condition text := plugin_reference.scan_predicates(jsonb_build_object('operation', 'scan', 'version', 3, 'predicates', jsonb_build_array(packet)),
    '{"id":"bigint","flag":"boolean","label":"text"}');
  source text := '(VALUES (1::BIGINT,true,''a''),(2,false,''b''),(3,NULL,''c''),
    (NULL,true,''a''),(NULL,NULL,NULL),(1,NULL,''b''),(2,true,NULL),(3,false,''a''),(0,false,''''),(-1,NULL,''it''''s'')) AS rows(id,flag,label)';
  actual text; expected text;
BEGIN
  IF condition IS NULL THEN RAISE EXCEPTION 'an exact tree was dropped: %', packet; END IF;
  EXECUTE format('SELECT coalesce(string_agg(r[''n'']::text, '','' ORDER BY r[''n'']::int), '''') FROM duckdb.query(%L) r',
    'SELECT n FROM (SELECT row_number() OVER () AS n, * FROM ' || source || ') x WHERE ' || condition) INTO actual;
  EXECUTE 'SELECT coalesce(string_agg(n::text, '','' ORDER BY n), '''') FROM (SELECT row_number() OVER () AS n, * FROM ' || replace(source, '::BIGINT', '::bigint')
    || ') x WHERE ' || expected_condition INTO expected;
  IF actual IS DISTINCT FROM expected THEN
    RAISE EXCEPTION 'tree rows differ: DuckDB % versus PostgreSQL %: % rendered %', actual, expected, expected_condition, condition;
  END IF;
END
$$;
-- pg_duckdb allows no subtransactions, so there is no exception handler here. The first failing tree stops the test and
-- gen_truth names the seed through its message.
DO $$
DECLARE
  seed int := 20260101;
  n int;
  tree record;
BEGIN
  FOR n IN 1..300 LOOP
    SELECT * INTO tree FROM plugin_test.gen_tree(seed, n, '', 4) AS t(packet jsonb, condition text);
    PERFORM plugin_test.gen_truth(tree.packet, tree.condition);
  END LOOP;
END
$$;
DROP FUNCTION plugin_test.gen_truth(jsonb, text);
DROP FUNCTION plugin_test.gen_tree(int, int, text, int);
DROP FUNCTION plugin_test.gen_leaf(int, int, text);
\echo ok - 300 generated trees select the same rows in DuckDB and PostgreSQL

-- An aggregate input is not rechecked by PostgreSQL, so every leaf of every tree needs an exact source type.
DO $$
DECLARE
  tail text := ',"group_by":[],"aggregates":[{"function":"count"}]}';
  exact jsonb := ('{"operation":"aggregate","version":3,"predicates":[
    {"op":"or","args":[{"column":"id","operator":"eq","type":"bigint","value":"1"},{"op":"not","args":[{"column":"flag","operator":"is_null","type":"boolean"}]}]}]' || tail)::jsonb;
BEGIN
  PERFORM * FROM plugin_reference.scan_aggregate(exact, '{"id":"bigint","flag":"boolean"}');
  PERFORM plugin_test.error(format('SELECT * FROM plugin_reference.scan_aggregate(%L::jsonb, ''{"id":"bigint","flag":"text"}'')', exact), '22023');
  PERFORM plugin_test.error(format('SELECT * FROM plugin_reference.scan_aggregate(%L::jsonb, ''{"id":"bigint"}'')', exact), '22023');
END
$$;
\echo ok - an aggregate over a tree needs an exact source type for every leaf

-- ==== Check: the rendered limit cuts the same rows as PostgreSQL ===============
-- Render scan_order and scan_limit for one request, run them in DuckDB over ten rows with ties, and compare the ids with the
-- first `limit` ids of the same order in PostgreSQL. The order ends with the unique id, so both engines cut the same rows.
CREATE FUNCTION plugin_test.page_truth(order_by jsonb, fetch_rows bigint, pg_order text) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE
  request jsonb := jsonb_build_object('operation', 'scan', 'version', 3, 'order_by', order_by, 'limit', fetch_rows);
  columns jsonb := '{"id":"bigint","grp":"bigint","label":"text"}';
  source text := '(VALUES (1,1,''a''),(2,1,''b''),(3,1,''c''),(4,2,''d''),(5,2,''e''),(6,3,''f''),(7,NULL,''g''),(8,NULL,''h''),(9,4,''i''),(10,4,NULL)) AS rows(id,grp,label)';
  duck_order text := plugin_reference.scan_order(request, columns);
  duck_limit text := plugin_reference.scan_limit(request, columns);
  actual text; expected text;
BEGIN
  IF duck_limit IS NULL THEN RAISE EXCEPTION 'a limit was dropped: %', request; END IF;
  EXECUTE format('SELECT coalesce(string_agg(r[''id'']::text, '','' ORDER BY r[''n'']::int), '''') FROM duckdb.query(%L) r',
    'SELECT id, row_number() OVER () AS n FROM (SELECT id, grp, label FROM ' || source || ' ' || duck_order || ' ' || duck_limit || ') x') INTO actual;
  EXECUTE format('SELECT coalesce(string_agg(id::text, '','' ORDER BY n), '''') FROM (SELECT id, row_number() OVER () AS n FROM (SELECT id, grp, label FROM %s %s LIMIT %s) y) z',
    source, pg_order, fetch_rows) INTO expected;
  IF actual IS DISTINCT FROM expected THEN
    RAISE EXCEPTION 'cut differs for %: DuckDB % versus PostgreSQL %', request, actual, expected;
  END IF;
END
$$;
DO $$
DECLARE
  by_grp jsonb := '[{"column":"grp","type":"bigint","direction":"asc","nulls":"last"},{"column":"id","type":"bigint","direction":"asc","nulls":"last"}]';
  by_grp_desc jsonb := '[{"column":"grp","type":"bigint","direction":"desc","nulls":"first"},{"column":"id","type":"bigint","direction":"desc","nulls":"first"}]';
  by_label jsonb := '[{"column":"label","type":"text","direction":"asc","nulls":"first"},{"column":"id","type":"bigint","direction":"asc","nulls":"last"}]';
  by_id jsonb := '[{"column":"id","type":"bigint","direction":"desc","nulls":"last"}]';
  fetch_rows bigint;
BEGIN
  FOREACH fetch_rows IN ARRAY ARRAY[0, 1, 3, 4, 6, 9, 10, 11, 100] LOOP
    PERFORM plugin_test.page_truth(by_grp, fetch_rows, 'ORDER BY grp NULLS LAST, id NULLS LAST');
    PERFORM plugin_test.page_truth(by_grp_desc, fetch_rows, 'ORDER BY grp DESC NULLS FIRST, id DESC NULLS FIRST');
    PERFORM plugin_test.page_truth(by_label, fetch_rows, 'ORDER BY label COLLATE "C" NULLS FIRST, id NULLS LAST');
    PERFORM plugin_test.page_truth(by_id, fetch_rows, 'ORDER BY id DESC NULLS LAST');
  END LOOP;
END
$$;
DROP FUNCTION plugin_test.page_truth(jsonb, bigint, text);
\echo ok - the rendered limit cuts the same rows as PostgreSQL for four orders with ties and a NULL group, at 9 fetch sizes

-- The limit is dropped when a predicate drops, because PostgreSQL then filters after the cut.
DO $$
DECLARE
  packet jsonb := '{
  "operation": "scan",
  "version": 3,
  "predicates": [
    {
      "column": "id",
      "operator": "gt",
      "type": "bigint",
      "value": "2"
    }
  ],
  "order_by": [
    {
      "column": "id",
      "type": "bigint",
      "direction": "asc",
      "nulls": "last"
    }
  ],
  "limit": 5
}';
BEGIN
  IF plugin_reference.scan_limit(packet, '{"id":"bigint"}') IS DISTINCT FROM 'LIMIT 5' THEN RAISE EXCEPTION 'an exact request lost its limit'; END IF;
  IF plugin_reference.scan_limit(packet, '{"id":"text"}') IS NOT NULL THEN RAISE EXCEPTION 'a dropped predicate kept the limit'; END IF;
  IF plugin_reference.scan_limit('{"operation":"scan","version":3,"order_by":[{"column":"id","type":"bigint","direction":"asc","nulls":"last"}]}', '{"id":"bigint"}') IS NOT NULL THEN
    RAISE EXCEPTION 'a request with no limit rendered one';
  END IF;
  IF plugin_reference.scan_limit('{
  "operation": "scan",
  "version": 3,
  "predicates": [
    {
      "op": "or",
      "args": [
        {
          "column": "id",
          "operator": "eq",
          "type": "bigint",
          "value": "1"
        },
        {
          "column": "flag",
          "operator": "is_null",
          "type": "boolean"
        }
      ]
    }
  ],
  "order_by": [
    {
      "column": "id",
      "type": "bigint",
      "direction": "asc",
      "nulls": "last"
    }
  ],
  "limit": 2
}',
      '{"id":"bigint","flag":"text"}') IS NOT NULL THEN
    RAISE EXCEPTION 'a dropped OR tree kept the limit';
  END IF;
END
$$;
\echo ok - scan_limit renders LIMIT for exact predicates and returns NULL when a predicate or a whole tree drops

-- Malformed limits raise 22023.
DO $$
DECLARE packet jsonb; count_ int := 0;
  base text := '"operation":"scan","version":3,"order_by":[{"column":"id","type":"bigint","direction":"asc","nulls":"last"}]';
BEGIN
  FOR packet IN SELECT * FROM unnest(ARRAY[
    ('{' || base || ',"limit":-1}')::jsonb, ('{' || base || ',"limit":1.5}')::jsonb, ('{' || base || ',"limit":"5"}')::jsonb,
    ('{' || base || ',"limit":null}')::jsonb, ('{' || base || ',"limit":true}')::jsonb, ('{' || base || ',"limit":9223372036854775808}')::jsonb,
    ('{' || base || ',"limit":[5]}')::jsonb,
    '{"operation":"scan","version":3,"limit":5}'::jsonb,
    '{
  "operation": "aggregate",
  "version": 3,
  "group_by": [],
  "aggregates": [
    {
      "function": "count"
    }
  ],
  "order_by": [
    {
      "column": "id",
      "type": "bigint",
      "direction": "asc",
      "nulls": "last"
    }
  ],
  "limit": 5
}'::jsonb
  ]) LOOP
    PERFORM plugin_test.error(format('SELECT plugin_reference.scan_limit(%L::jsonb, ''{"id":"bigint"}'')', packet), '22023');
    count_ := count_ + 1;
  END LOOP;
  IF count_ <> 9 THEN RAISE EXCEPTION 'expected 9 packets, ran %', count_; END IF;
END
$$;
\echo ok - 9 malformed limits raise 22023: negative, fractional, string, null, Boolean, too large, array, no order, aggregate

-- Malformed trees.
DO $$
DECLARE packet jsonb; count_ int := 0;
BEGIN
  FOR packet IN SELECT value FROM jsonb_array_elements($json$[
    {"op":"or","args":[]},
    {"op":"and"},
    {"op":"or","args":{}},
    {"op":"not","args":[{"column":"id","operator":"eq","type":"bigint","value":"1"},{"column":"id","operator":"eq","type":"bigint","value":"2"}]},
    {"op":"not","args":[]},
    {"op":"xor","args":[{"column":"id","operator":"eq","type":"bigint","value":"1"}]},
    {"op":1,"args":[{"column":"id","operator":"eq","type":"bigint","value":"1"}]},
    {"op":"or","args":[{"column":"id","operator":"eq","type":"bigint","value":"1"}],"column":"id"},
    {"op":"or","args":[{"column":"id","operator":"eq","type":"bigint","value":"1"}],"sql":"1=1"},
    {"op":"or","args":[null]},
    {"op":"or","args":[{"op":"and","args":[]}]},
    {"op":"or","args":[{"column":"id","operator":"eq","type":"bigint","value":"1;SELECT 1"}]},
    {"op":"or","args":[{"column":"other","operator":"eq","type":"bigint","value":"1"}]},
    {"column":"id","operator":"distinct","type":"bigint"},
    {"column":"id","operator":"distinct","type":"bigint","value":["1"]},
    {"column":"flag","operator":"distinct","type":"boolean","value":"true"}
  ]$json$::jsonb) LOOP
    PERFORM plugin_test.error(format('SELECT plugin_reference.scan_predicates(%L::jsonb,''{"id":"bigint","flag":"boolean"}'')',
      jsonb_build_object('operation', 'scan', 'version', 3, 'predicates', jsonb_build_array(packet))), '22023');
    count_ := count_ + 1;
  END LOOP;
  IF count_ <> 16 THEN RAISE EXCEPTION 'expected 16 malformed trees, ran %', count_; END IF;
END
$$;
\echo ok - 16 malformed trees raise 22023

-- Depth: a tree of 32 levels renders, and a tree of 33 levels raises 22023.
DO $$
DECLARE node jsonb; levels int; rendered text;
BEGIN
  FOREACH levels IN ARRAY ARRAY[32, 33] LOOP
    node := '{"column":"id","operator":"eq","type":"bigint","value":"1"}';
    FOR i IN 2..levels LOOP
      node := jsonb_build_object('op', 'not', 'args', jsonb_build_array(node));
    END LOOP;
    IF levels = 32 THEN
      rendered := plugin_reference.scan_predicates(jsonb_build_object('operation', 'scan', 'version', 3, 'predicates', jsonb_build_array(node)), '{"id":"bigint"}');
      IF rendered IS NULL THEN RAISE EXCEPTION 'a tree of 32 levels was dropped'; END IF;
    ELSE
      PERFORM plugin_test.error(format('SELECT plugin_reference.scan_predicates(%L::jsonb,''{"id":"bigint"}'')',
        jsonb_build_object('operation', 'scan', 'version', 3, 'predicates', jsonb_build_array(node))), '22023');
    END IF;
  END LOOP;
END
$$;
\echo ok - a tree of 32 levels renders and a tree of 33 levels raises 22023



-- ==== Check: ordering packets =================================================
-- Ordering must reject invalid keys instead of silently returning unsorted rows.
DO $$
DECLARE packet jsonb;
BEGIN
  FOR packet IN SELECT value FROM jsonb_array_elements($json$[
    {"order_by":null},{"order_by":[]},{"order_by":[null]},
    {"order_by":[{"column":"other","type":"bigint","direction":"asc","nulls":"last"}]},
    {"order_by":[{"column":"id","type":"double precision","direction":"asc","nulls":"last"}]},
    {"order_by":[{"column":"id","type":"date","direction":"asc","nulls":"last"}]},
    {"order_by":[{"column":"id","type":"bigint","direction":"asc"}]},
    {"order_by":[{"column":"id","type":"bigint","direction":"asc","nulls":"last","sql":"TRUE"}]},
    {"order_by":[{"column":"id","type":"bigint","direction":"ASC","nulls":"last"}]},
    {"order_by":[{"column":"id);SELECT 1","type":"bigint","direction":"asc","nulls":"last"}]},
    {"order_by":[{"column":"id","type":"bigint","direction":"asc;SELECT 1","nulls":"last"}]},
    {"order_by":[{"column":"id","type":"bigint","direction":"asc","nulls":"last;SELECT 1"}]}
  ]$json$::jsonb) LOOP
    PERFORM plugin_test.error(format('SELECT plugin_reference.scan_order(%L::jsonb,''{"id":"bigint"}'')',packet),'22023');
  END LOOP;
END
$$;
\echo ok - 12 invalid ordering packets raise 22023
-- Trusted ordering capabilities must match exactly, including NULL metadata.
DO $$
DECLARE capability jsonb; packet jsonb := '{"operation":"scan","version":3,"order_by":[{"column":"id","type":"bigint","direction":"asc","nulls":"last"}]}';
BEGIN
  FOREACH capability IN ARRAY ARRAY['null'::jsonb,'"boolean"'::jsonb,'"double precision"'::jsonb] LOOP
    PERFORM plugin_test.error(format('SELECT plugin_reference.scan_order(%L::jsonb,%L::jsonb)',packet,jsonb_build_object('id',capability)),'22023');
  END LOOP;
END
$$;
\echo ok - an ordering capability of NULL, boolean or double precision for a bigint key raises 22023


-- ==== Check: quoting and key order ============================================
-- Identifier quoting and key precedence survive the SQL-to-DuckDB boundary.
DO $$
DECLARE tail text; item record; ids bigint[] := ARRAY[]::bigint[];
BEGIN
  tail := plugin_reference.scan_order(
    '{
  "operation": "scan",
  "version": 3,
  "order_by": [
    {
      "column": "flag",
      "type": "boolean",
      "direction": "desc",
      "nulls": "last"
    },
    {
      "column": "odd''name",
      "type": "bigint",
      "direction": "asc",
      "nulls": "first"
    }
  ]
}',
    '{"flag":"boolean","odd''name":"bigint"}');
  FOR item IN EXECUTE format('SELECT r[''id'']::bigint AS id FROM duckdb.query(%L) r',
    'SELECT "odd''name" AS id FROM (VALUES (3,true),(1,true),(2,false),(NULL,true)) AS rows("odd''name",flag) ' || tail) LOOP
    ids := array_append(ids,item.id);
  END LOOP;
  IF ids IS DISTINCT FROM ARRAY[NULL,1,3,2]::bigint[] THEN RAISE EXCEPTION 'quoted ordering changed: %',ids; END IF;
END
$$;
\echo ok - a column name with a quote and the order of two keys survive the trip to DuckDB

-- ==== Cleanup =================================================================
DROP FUNCTION plugin_test.truth(jsonb,text);
\o
SELECT 'pg_data_proxy request contracts passed';
