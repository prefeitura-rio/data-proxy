\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages = warning;

-- This binding belongs to the test, not to the installed extension SQL.
CREATE FUNCTION plugin_test.policy_filter(jsonb) RETURNS text
AS '$libdir/pg_data_proxy_duckdb', 'pg_data_proxy_policy_filter' LANGUAGE C STABLE;

CREATE FUNCTION plugin_test.policy_case(label text, policy jsonb, expected text) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE condition text; actual text;
BEGIN
  condition := plugin_test.policy_filter(policy);
  IF condition IS NULL THEN
    actual := '';
  ELSE
    EXECUTE format($q$SELECT coalesce(string_agg(r['id']::text, ',' ORDER BY r['id']::bigint), '')
      FROM duckdb.query(%L) r$q$,
      'SELECT id FROM (VALUES (1, ''u1'', 10), (2, ''u2'', 20), (3, ''u3'', 30)) t(id, unit, qty) '
      || 'WHERE ' || condition || ' AND (false OR true)') INTO actual;
  END IF;
  IF actual IS DISTINCT FROM expected THEN
    RAISE EXCEPTION 'policy %: got %, expected %', label, actual, expected;
  END IF;
END $$;

SELECT plugin_test.policy_case(label, policy, expected) FROM (VALUES
 ('no grant', NULL::jsonb, ''),
 ('wildcard', '{"all":true}'::jsonb, '1,2,3'),
 ('one unit', '{"any_of":[{"all_of":[{"column":"unit","type":"VARCHAR","values":["u1"]}]}]}'::jsonb, '1'),
 ('decimal unit', '{"any_of":[{"all_of":[{"column":"qty","type":"DECIMAL(10,2)","values":["20.00"]}]}]}'::jsonb, '2'),
 ('two units', '{"any_of":[{"all_of":[{"column":"unit","type":"VARCHAR","values":["u1","u3"]}]}]}'::jsonb, '1,3'),
 ('interval', '{"any_of":[{"all_of":[{"column":"qty","type":"BIGINT","intervals":[{"type":"number","lower":"10","upper":"30","bounds":"[)"}]}]}]}'::jsonb, '1,2'),
 ('units or intervals', '{"any_of":[{"all_of":[{"column":"qty","type":"BIGINT","values":["30"],"intervals":[{"type":"number","upper":"10","bounds":"[]"}]}]}]}'::jsonb, '1,3'),
 ('rules in one group', '{"any_of":[{"all_of":[{"column":"unit","type":"VARCHAR","values":["u1","u2"]},{"column":"qty","type":"BIGINT","values":["20"]}]}]}'::jsonb, '2'),
 ('several groups', '{"any_of":[{"all_of":[{"column":"unit","type":"VARCHAR","values":["u1"]}]},{"all_of":[{"column":"qty","type":"BIGINT","values":["30"]}]}]}'::jsonb, '1,3'),
 ('quoted value', '{"any_of":[{"all_of":[{"column":"unit","type":"VARCHAR","values":["u1'') OR true --"]}]}]}'::jsonb, '')
) cases(label, policy, expected);
DO $$
DECLARE condition text; actual boolean;
BEGIN
  condition := plugin_test.policy_filter('{"any_of":[{"all_of":[{"column":"flags","type":"VARCHAR[]","values":["u2"]},{"column":"enabled","type":"BOOLEAN","values":["true"]}]}]}');
  EXECUTE format($q$SELECT r['ok']::boolean FROM duckdb.query(%L) r$q$,
    'SELECT count(*) = 1 AS ok FROM (VALUES ([''u1'', ''u2''], true), ([''u2''], false), ([''u3''], true)) t(flags, enabled) WHERE ' || condition) INTO actual;
  IF actual IS NOT TRUE THEN RAISE EXCEPTION 'list and boolean policy failed'; END IF;
END $$;
\echo ok - policies preserve groups, values and intervals under a pushed OR true

DO $$
DECLARE policy jsonb; rejected boolean;
BEGIN
  FOR policy IN SELECT value FROM jsonb_array_elements('[
    {}, {"all":false}, {"all":true,"sql":"true"}, {"any_of":[]},
    {"any_of":[{"all_of":[{"column":"qty","type":"BIGINT","ranges":[{"type":"number","lower":"1","bounds":"[]"}]}]}]},
    {"any_of":[{"all_of":[]}]},
    {"any_of":[{"all_of":[],"sql":"true"}]},
    {"any_of":[{"all_of":[{"column":"unit","type":"VARCHAR","values":["u1"],"sql":"true"}]}]},
    {"any_of":[{"all_of":[{"column":"qty","type":"BIGINT","values":["1 OR true"]}]}]},
    {"any_of":[{"all_of":[{"column":"qty","type":"BIGINT); SELECT 1; --","values":["1"]}]}]},
    {"any_of":[{"all_of":[{"column":"unit","type":"VARCHAR","values":[]}]}]},
    {"any_of":[{"all_of":[{"column":"unit","type":"VARCHAR","values":[null]}]}]},
    {"any_of":[{"all_of":[{"column":"qty","type":"BIGINT","intervals":[{"type":"number","lower":"1","bounds":"[]","sql":"true"}]}]}]}
  ]'::jsonb) LOOP
    rejected := false;
    BEGIN
      PERFORM plugin_test.policy_filter(policy);
    EXCEPTION WHEN invalid_parameter_value OR invalid_text_representation THEN
      rejected := true;
    END;
    IF NOT rejected THEN RAISE EXCEPTION 'invalid policy accepted: %', policy; END IF;
  END LOOP;
END $$;
\echo ok - unknown keys and malformed policies fail closed

DO $$
DECLARE item record; condition text; actual text;
BEGIN
  FOR item IN SELECT * FROM (VALUES
    ('scalar', '{"column":"qualify","type":"VARCHAR","values":["u1"]}'::jsonb,
      '(VALUES (1,''u1''),(2,''u2'')) t(id,"qualify")'),
    ('list', '{"column":"qualify","type":"VARCHAR[]","values":["u1"]}'::jsonb,
      '(VALUES (1,[''u1'']),(2,[''u2''])) t(id,"qualify")'),
    ('number interval', '{"column":"qualify","type":"BIGINT","intervals":[{"type":"number","lower":"10","upper":"20","bounds":"[)"}]}'::jsonb,
      '(VALUES (1,10),(2,20)) t(id,"qualify")'),
    ('date interval', '{"column":"qualify","type":"DATE","intervals":[{"type":"date","lower":"2026-01-01","upper":"2026-01-02","bounds":"[)"}]}'::jsonb,
      '(VALUES (1,DATE ''2026-01-01''),(2,DATE ''2026-01-02'')) t(id,"qualify")')
  ) cases(label,rule,source) LOOP
    condition := plugin_test.policy_filter(jsonb_build_object('any_of',jsonb_build_array(
      jsonb_build_object('all_of',jsonb_build_array(item.rule)))));
    EXECUTE format('SELECT string_agg(r[''id'']::text,'','') FROM duckdb.query(%L) r',
      'SELECT id FROM ' || item.source || ' WHERE ' || condition) INTO actual;
    IF actual IS DISTINCT FROM '1' THEN RAISE EXCEPTION 'reserved identifier %: %',item.label,actual; END IF;
  END LOOP;
END $$;

DROP FUNCTION plugin_test.policy_case(text, jsonb, text);
DROP FUNCTION plugin_test.policy_filter(jsonb);
\o
SELECT 'pg_data_proxy policy renderer passed';
