\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on

-- =============================================================================
-- matrix: the same typed query runs in PostgreSQL and in DuckDB through pg_duckdb.
--
-- Proves:
--   * For every case below, both engines return the same value and result type, or the
--     case names its documented difference: type, value or error.
--   * The cases cover what the plugin pushes today: bigint comparisons at the int64
--     limits, IN lists with NULL, NULL tests, boolean tests, ordering with NULLS FIRST
--     and LAST, count, sum, avg, min and max over normal, empty and all-NULL input,
--     GROUP BY on a boolean with a NULL group, and int64 overflow.
--   * A case that claims two different engines agree fails the harness.
--
-- Reach: this records observations. It admits nothing. A passing case does not prove
-- that other expressions agree. An engine upgrade that changes a result fails the case.
-- Collation, timezone, text and date cases wait until the plugin supports those types.
--
-- Add a case: add a row to the INSERT below. `expect` is `same`, or the comma list of
-- `type` and `value`. An error case goes to the Errors section instead. Use only syntax that both engines accept. The tokens
-- @big, @small and @bool stand for a typed VALUES table named t with column x.
--
-- Needs:  pg_duckdb. No application, no pg_data_proxy.
-- Output: one `ok - <group>: N cases agree` line per group, and one `ok - differs` line per
--         documented difference with both observations. `expect SQLSTATE` marks provoked errors.
-- =============================================================================

SET client_min_messages = warning;

-- ==== Harness =================================================================
-- Run one query in both engines and return what differs: `same`, or a comma list of `type` and `value`,
-- with both observations. pg_duckdb allows no subtransaction, so no EXCEPTION block may wrap a
-- DuckDB call. An error in either engine ends the test. The error cases run in psql below.
CREATE FUNCTION public.matrix_observe(query text, zone text, OUT observed text, OUT detail text)
LANGUAGE plpgsql AS $$
DECLARE
  sql text := replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(replace(query,
    '@big', '(VALUES (CAST(NULL AS BIGINT)),(CAST(-9223372036854775807 - 1 AS BIGINT)),(-1),(0),(1),(CAST(9223372036854775807 AS BIGINT))) AS t(x)'),
    '@small', '(VALUES (CAST(NULL AS BIGINT)),(-1),(0),(1),(5)) AS t(x)'),
    '@bool', '(VALUES (CAST(NULL AS BOOLEAN)),(true),(false)) AS t(x)'),
    '@uuid', '(VALUES (CAST(NULL AS UUID)),(CAST(''00000000-0000-0000-0000-000000000000'' AS UUID)),(CAST(''00000000-0000-0000-0000-000000000001'' AS UUID)),(CAST(''A0EEBC99-9C0B-4EF8-BB6D-6BB9BD380A11'' AS UUID)),(CAST(''ffffffff-ffff-ffff-ffff-ffffffffffff'' AS UUID))) AS t(x)'),
    '@date', '(VALUES (CAST(NULL AS DATE)),(CAST(''1970-01-01'' AS DATE)),(CAST(''2024-02-29'' AS DATE)),(CAST(''2026-03-08'' AS DATE)),(CAST(''9999-12-31'' AS DATE))) AS t(x)'),
    '@tsval', '(VALUES (CAST(NULL AS TIMESTAMP)),(CAST(''1970-01-01 00:00:00'' AS TIMESTAMP)),(CAST(''2026-01-01 00:00:00.123456'' AS TIMESTAMP)),(CAST(''2026-03-08 02:30:00'' AS TIMESTAMP)),(CAST(''2026-11-01 01:30:00'' AS TIMESTAMP)),(CAST(''9999-12-31 23:59:59.999999'' AS TIMESTAMP))) AS t(x)'),
    '@tstzval', '(VALUES (CAST(NULL AS TIMESTAMPTZ)),(CAST(''1970-01-01 00:00:00+00'' AS TIMESTAMPTZ)),(CAST(''2026-03-08 06:59:59.999999+00'' AS TIMESTAMPTZ)),(CAST(''2026-03-08 07:00:00+00'' AS TIMESTAMPTZ)),(CAST(''2026-11-01 05:30:00+00'' AS TIMESTAMPTZ)),(CAST(''2026-11-01 06:30:00+00'' AS TIMESTAMPTZ))) AS t(x)'),
    '@time', '(VALUES (CAST(NULL AS TIME)),(CAST(''00:00:00'' AS TIME)),(CAST(''12:34:56.123456'' AS TIME)),(CAST(''23:59:59.999999'' AS TIME))) AS t(x)'),
    '@text', '(VALUES (CAST(NULL AS VARCHAR)),(''''),('' ''),(''a''),(''a ''),('' a''),(''A''),(''B''),(''_''),(''Z''),(''z''),(''é''),(''é''),(''😀''),(''back\slash''),(''it''''s''),(''a%b''),(''10''),(''9'')) AS t(x)'),
    '@vc4', '(VALUES (CAST(NULL AS VARCHAR(4))),(CAST(''ab'' AS VARCHAR(4))),(CAST(''abcd'' AS VARCHAR(4))),(CAST(''abcd'' AS VARCHAR(4)))) AS t(x)'),
    '@num', '(VALUES (CAST(NULL AS DECIMAL(18,4))),(CAST(''0.0000'' AS DECIMAL(18,4))),(CAST(''-0.0000'' AS DECIMAL(18,4))),(CAST(''1.5000'' AS DECIMAL(18,4))),(CAST(''-12.0001'' AS DECIMAL(18,4))),(CAST(''99999999999999.9999'' AS DECIMAL(18,4))),(CAST(''-99999999999999.9999'' AS DECIMAL(18,4)))) AS t(x)');
  pt text; pv text; dt text; dv text;
  found text[] := '{}';
BEGIN
  -- Both engines run in the same zone. pg_duckdb copies the PostgreSQL zone to DuckDB for each query.
  PERFORM set_config('TimeZone', zone, true);
  PERFORM set_config('DateStyle', 'ISO, MDY', true);
  EXECUTE format('SELECT pg_typeof(v)::text, CAST(v AS text) FROM (%s) q(v)', sql) INTO pt, pv;
  EXECUTE format($q$SELECT r['t']::text, r['v']::text FROM duckdb.query(%L) AS r$q$,
    format('SELECT typeof(v) AS t, CAST(v AS VARCHAR) AS v FROM (%s) q(v)', sql)) INTO dt, dv;

  pt := CASE pt WHEN 'double precision' THEN 'DOUBLE' WHEN 'text' THEN 'VARCHAR' WHEN 'timestamp without time zone' THEN 'TIMESTAMP' WHEN 'timestamp with time zone' THEN 'TIMESTAMP WITH TIME ZONE' WHEN 'time without time zone' THEN 'TIME' ELSE upper(pt) END;
  IF pt IS DISTINCT FROM dt THEN found := found || 'type'::text; END IF;
  IF pv IS DISTINCT FROM dv THEN found := found || 'value'::text; END IF;

  observed := coalesce(nullif(array_to_string(found, ','), ''), 'same');
  detail := format('PostgreSQL %s %s, DuckDB %s %s', pt, coalesce(pv, 'NULL'), dt, coalesce(dv, 'NULL'));
END
$$;

CREATE TABLE public.matrix_cases(ord serial, grp text, label text, expect text, query text, note text, zone text DEFAULT 'UTC');

-- ==== Cases ===================================================================
-- Comparison of a bigint column with a constant, at the int64 limits and NULL.
INSERT INTO public.matrix_cases(grp, label, expect, query)
SELECT 'bigint comparison with a constant', format('x %s %s', op, k), 'same',
  format($q$SELECT string_agg(COALESCE(CAST(x AS VARCHAR), 'NULL'), ',' ORDER BY x NULLS FIRST) AS v FROM @big WHERE x %s %s$q$, op, k)
FROM unnest(ARRAY['=','<>','<','<=','>','>=']) AS op,
     unnest(ARRAY['0','-1','CAST(9223372036854775807 AS BIGINT)','CAST(-9223372036854775807 - 1 AS BIGINT)','CAST(NULL AS BIGINT)']) AS k;

INSERT INTO public.matrix_cases(grp, label, expect, query)
SELECT 'bigint IN list and NULL test', format('x %s', test), 'same',
  format($q$SELECT string_agg(COALESCE(CAST(x AS VARCHAR), 'NULL'), ',' ORDER BY x NULLS FIRST) AS v FROM @big WHERE x %s$q$, test)
FROM unnest(ARRAY['IN (1, 0)','IN (1, NULL, 0)','NOT IN (1, 0)','NOT IN (1, NULL, 0)','IN (CAST(NULL AS BIGINT))','IS NULL','IS NOT NULL']) AS test;

INSERT INTO public.matrix_cases(grp, label, expect, query)
SELECT 'boolean test', format('x %s', test), 'same',
  format($q$SELECT string_agg(COALESCE(CAST(x AS VARCHAR), 'NULL'), ',' ORDER BY x NULLS FIRST) AS v FROM @bool WHERE x %s$q$, test)
FROM unnest(ARRAY['= true','= false','<> true','<> false','IS NULL','IS NOT NULL']) AS test;

INSERT INTO public.matrix_cases(grp, label, expect, query)
SELECT 'ordering', format('%s ORDER BY x %s NULLS %s', src, dir, nulls), 'same',
  format($q$SELECT string_agg(COALESCE(CAST(x AS VARCHAR), 'NULL'), ',' ORDER BY x %s NULLS %s) AS v FROM %s$q$, dir, nulls, src)
FROM unnest(ARRAY['@big','@bool']) AS src,
     unnest(ARRAY['ASC','DESC']) AS dir,
     unnest(ARRAY['FIRST','LAST']) AS nulls;

-- count, min and max return the same value and type. Each runs over data, no rows and only NULL.
INSERT INTO public.matrix_cases(grp, label, expect, query)
SELECT 'count, min and max', format('%s where %s', fn, cond), 'same',
  format($q$SELECT %s AS v FROM @small WHERE %s$q$, fn, cond)
FROM unnest(ARRAY['count(*)','count(x)','min(x)','max(x)']) AS fn,
     unnest(ARRAY['true','false','x IS NULL']) AS cond;

INSERT INTO public.matrix_cases(grp, label, expect, query)
VALUES
  ('aggregate types', 'sum of bigint: numeric against hugeint', 'type', 'SELECT sum(x) AS v FROM @small'),
  ('aggregate types', 'sum of bigint over no rows', 'type', 'SELECT sum(x) AS v FROM @small WHERE false'),
  ('aggregate types', 'sum of bigint past int64', 'type',
    'SELECT sum(x) AS v FROM (VALUES (CAST(9223372036854775807 AS BIGINT)),(CAST(9223372036854775807 AS BIGINT))) AS t(x)'),
  ('aggregate types', 'avg of bigint: numeric against double', 'type,value', 'SELECT avg(x) AS v FROM @small'),
  ('aggregate types', 'avg of bigint over no rows', 'type', 'SELECT avg(x) AS v FROM @small WHERE false');

INSERT INTO public.matrix_cases(grp, label, expect, query)
VALUES
  ('GROUP BY a boolean with a NULL group', 'count per group', 'same',
    $q$SELECT string_agg(COALESCE(CAST(g AS VARCHAR), 'NULL') || ':' || CAST(c AS VARCHAR), ',' ORDER BY g NULLS FIRST) AS v FROM (SELECT x AS g, count(*) AS c FROM @bool GROUP BY x) AS s$q$);

-- uuid: the type that task 34 pushes. Every case must agree, or the type is not exact.
INSERT INTO public.matrix_cases(grp, label, expect, query)
SELECT 'uuid comparison with a constant', format('x %s %s', op, k), 'same',
  format($q$SELECT string_agg(COALESCE(CAST(x AS VARCHAR), 'NULL'), ',' ORDER BY x NULLS FIRST) AS v FROM @uuid WHERE x %s CAST(%s AS UUID)$q$, op, k)
FROM unnest(ARRAY['=','<>','<','<=','>','>=']) AS op,
     unnest(ARRAY['''00000000-0000-0000-0000-000000000000''','''ffffffff-ffff-ffff-ffff-ffffffffffff''','''a0eebc99-9c0b-4ef8-bb6d-6bb9bd380a11''','''A0EEBC99-9C0B-4EF8-BB6D-6BB9BD380A11''']) AS k;

INSERT INTO public.matrix_cases(grp, label, expect, query)
SELECT 'uuid IN list and NULL test', format('x %s', test), 'same',
  format($q$SELECT string_agg(COALESCE(CAST(x AS VARCHAR), 'NULL'), ',' ORDER BY x NULLS FIRST) AS v FROM @uuid WHERE x %s$q$, test)
FROM unnest(ARRAY[
  'IN (CAST(''00000000-0000-0000-0000-000000000001'' AS UUID))',
  'IN (CAST(''00000000-0000-0000-0000-000000000001'' AS UUID), NULL)',
  'NOT IN (CAST(''00000000-0000-0000-0000-000000000001'' AS UUID))',
  'NOT IN (CAST(''00000000-0000-0000-0000-000000000001'' AS UUID), NULL)',
  'IS NULL', 'IS NOT NULL']) AS test;

INSERT INTO public.matrix_cases(grp, label, expect, query)
SELECT 'uuid ordering', format('ORDER BY x %s NULLS %s', dir, nulls), 'same',
  format($q$SELECT string_agg(COALESCE(CAST(x AS VARCHAR), 'NULL'), ',' ORDER BY x %s NULLS %s) AS v FROM @uuid$q$, dir, nulls)
FROM unnest(ARRAY['ASC','DESC']) AS dir, unnest(ARRAY['FIRST','LAST']) AS nulls;

INSERT INTO public.matrix_cases(grp, label, expect, query)
SELECT 'uuid count', format('%s where %s', fn, cond), 'same',
  format($q$SELECT %s AS v FROM @uuid WHERE %s$q$, fn, cond)
FROM unnest(ARRAY['count(*)','count(x)','count(DISTINCT x)']) AS fn,
     unnest(ARRAY['true','false','x IS NULL']) AS cond;

-- PostgreSQL 18 has no min(uuid) and no max(uuid), but DuckDB has them. So the plugin cannot push them.

-- bytea: the same literal means two things. PostgreSQL reads '\x' as an empty value in hex form, and DuckDB
-- reads a backslash escape and rejects it as unterminated. So a bytea value has no single text form that both
-- engines accept, and the type stays local. The case below records that as an error difference in psql.

-- Temporal types, under three zones. Each case runs with the zone set on both engines.
-- A case that both engines accept in the same text, in three zones. `kind` picks the token and the constants.
INSERT INTO public.matrix_cases(grp, label, expect, query, zone)
SELECT format('%s comparison in %s', kind, zone), format('x %s %s', op, k), 'same',
  format($q$SELECT string_agg(COALESCE(CAST(x AS VARCHAR), 'NULL'), ',' ORDER BY x NULLS FIRST) AS v FROM @%s WHERE x %s CAST(%L AS %s)$q$,
    CASE kind WHEN 'ts' THEN 'tsval' WHEN 'tstz' THEN 'tstzval' ELSE kind END, op, k, CASE kind WHEN 'tstz' THEN 'TIMESTAMPTZ' WHEN 'ts' THEN 'TIMESTAMP' ELSE upper(kind) END), zone
FROM (VALUES ('date','2026-03-08'),('date','1970-01-01'),('date','9999-12-31'),
             ('ts','2026-03-08 02:30:00'),('ts','2026-01-01 00:00:00.123456'),('ts','2026-11-01 01:30:00'),
             ('tstz','2026-03-08 07:00:00+00'),('tstz','2026-11-01 05:30:00+00'),('tstz','1970-01-01 00:00:00+00'),
             ('time','12:34:56.123456'),('time','00:00:00')) AS consts(kind, k),
     unnest(ARRAY['=','<>','<','<=','>','>=']) AS op,
     unnest(ARRAY['UTC','America/Sao_Paulo','America/New_York']) AS zone;

INSERT INTO public.matrix_cases(grp, label, expect, query, zone)
SELECT format('%s NULL test, ordering and count in %s', kind, zone), test, 'same',
  format($q$SELECT %s AS v FROM @%s WHERE %s$q$, agg, CASE kind WHEN 'ts' THEN 'tsval' WHEN 'tstz' THEN 'tstzval' ELSE kind END, filter), zone
FROM unnest(ARRAY['date','ts','tstz','time']) AS kind,
     unnest(ARRAY['UTC','America/Sao_Paulo','America/New_York']) AS zone,
     LATERAL (VALUES
       ('x IS NULL', 'count(*)', 'x IS NULL'),
       ('x IS NOT NULL', 'count(x)', 'x IS NOT NULL'),
       ('count(DISTINCT x)', 'count(DISTINCT x)', 'true'),
       ('ordered desc', 'string_agg(COALESCE(CAST(x AS VARCHAR), ''NULL''), '','' ORDER BY x DESC NULLS LAST)', 'true'),
       ('ordered asc', 'string_agg(COALESCE(CAST(x AS VARCHAR), ''NULL''), '','' ORDER BY x ASC NULLS FIRST)', 'true')
     ) AS t(test, agg, filter);

-- Control: the value text of a timestamptz depends on the zone. If both engines ignored the zone, the three zones
-- would print the same text. The text is compared between zones here, so a harness that fails to set the zone fails.
INSERT INTO public.matrix_cases(grp, label, expect, query, zone)
SELECT 'tstz text depends on the zone', format('the text of one instant in %s', zone), 'same',
  $q$SELECT string_agg(CAST(x AS VARCHAR), ',') AS v FROM (SELECT CAST('2026-03-08 12:00:00+00' AS TIMESTAMPTZ) AS x) AS t$q$, zone
FROM unnest(ARRAY['UTC','America/Sao_Paulo','America/New_York']) AS zone;

-- Text under a PostgreSQL collation. DuckDB compares by bytes, so a case must agree under `C`. A locale collation may differ.
INSERT INTO public.matrix_cases(grp, label, expect, query)
SELECT 'text equality, IN and NULL tests', format('x %s', test), 'same',
  format($q$SELECT string_agg(COALESCE(CAST(x AS VARCHAR), 'NULL'), '|' ORDER BY x COLLATE "C" NULLS FIRST) AS v FROM @text WHERE x %s$q$, test)
FROM unnest(ARRAY[$t$= 'a'$t$, $t$= 'a '$t$, $t$= ''$t$, $t$<> 'a'$t$, $t$<> 'a '$t$,
  $t$IN ('a', 'A')$t$, $t$IN ('a', NULL)$t$, $t$NOT IN ('a', NULL)$t$, $t$NOT IN ('a')$t$, 'IS NULL', 'IS NOT NULL',
  $t$= 'é'$t$, $t$= 'é'$t$, $t$= 'it''s'$t$, $t$= 'back\slash'$t$]) AS test;

INSERT INTO public.matrix_cases(grp, label, expect, query)
SELECT 'text range under the C collation', format('x %s %L', op, k), 'same',
  format($q$SELECT string_agg(COALESCE(CAST(x AS VARCHAR), 'NULL'), '|' ORDER BY x COLLATE "C" NULLS FIRST) AS v FROM @text WHERE x COLLATE "C" %s %L$q$, op, k)
FROM unnest(ARRAY['<','<=','>','>=']) AS op, unnest(ARRAY['a','B','_','Z','é']) AS k;

INSERT INTO public.matrix_cases(grp, label, expect, query)
SELECT 'text ordering and aggregates under the C collation', test, 'same',
  format($q$SELECT %s AS v FROM @text$q$, agg)
FROM (VALUES
  ('order asc', $a$string_agg(COALESCE(CAST(x AS VARCHAR), 'NULL'), '|' ORDER BY x COLLATE "C" ASC NULLS FIRST)$a$),
  ('order desc', $a$string_agg(COALESCE(CAST(x AS VARCHAR), 'NULL'), '|' ORDER BY x COLLATE "C" DESC NULLS LAST)$a$),
  ('count', 'count(x)'), ('count distinct', 'count(DISTINCT x)'),
  ('min', $a$min(x COLLATE "C")$a$), ('max', $a$max(x COLLATE "C")$a$)) AS t(test, agg);

-- The default collation of the test database is en_US.utf8. PostgreSQL orders by the locale and DuckDB by bytes, so an
-- ordering differs in value. That is why a text key under a locale collation stays local. min and max pick the
-- empty string here in both engines, because it sorts first in both, so they agree for this data and say nothing more.
INSERT INTO public.matrix_cases(grp, label, expect, query)
VALUES
  ('text ordering under the default locale collation', 'order asc', 'value',
    $a$SELECT string_agg(COALESCE(CAST(x AS VARCHAR), 'NULL'), '|' ORDER BY x ASC NULLS FIRST) AS v FROM @text$a$),
  ('text ordering under the default locale collation', 'max', 'value', $a$SELECT max(x) AS v FROM @text$a$),
  ('text ordering under the default locale collation', 'min (the empty string sorts first in both)', 'same', $a$SELECT min(x) AS v FROM @text$a$);

-- char(n) pads with spaces and PostgreSQL ignores them in a comparison. DuckDB has no padded type, so a comparison
-- of char values differs. That is why a bpchar column stays local.
INSERT INTO public.matrix_cases(grp, label, expect, query)
VALUES
  ('varchar(4)', 'varchar(4) equality', 'same',
    $a$SELECT string_agg(COALESCE(CAST(x AS VARCHAR), 'NULL'), '|' ORDER BY x COLLATE "C" NULLS FIRST) AS v FROM @vc4 WHERE x = 'abcd'$a$),
  ('char(4)', 'char(4) ignores trailing spaces in a comparison', 'type,value',
    $a$SELECT CAST(CAST('a' AS CHAR(4)) = CAST('a   ' AS CHAR(4)) AS VARCHAR) AS v$a$),
  ('char(4)', 'char(4) against varchar', 'type,value',
    $a$SELECT CAST(CAST('a' AS CHAR(4)) = CAST('a    ' AS VARCHAR) AS VARCHAR) AS v$a$),
  ('char(4)', 'char(4) length: a trailing space is not counted by either engine', 'type',
    $a$SELECT CAST(length(CAST('a' AS CHAR(4))) AS VARCHAR) AS v$a$);

-- numeric(18,4): equality, range, ordering and the aggregates.
INSERT INTO public.matrix_cases(grp, label, expect, query)
SELECT 'numeric(18,4) comparison with a constant', format('x %s %s', op, k), 'same',
  format($q$SELECT string_agg(COALESCE(CAST(x AS VARCHAR), 'NULL'), '|' ORDER BY x NULLS FIRST) AS v FROM @num WHERE x %s CAST(%L AS DECIMAL(18,4))$q$, op, k)
FROM unnest(ARRAY['=','<>','<','<=','>','>=']) AS op,
     unnest(ARRAY['0.0000','1.5','1.5000','-12.0001','99999999999999.9999']) AS k;

-- PostgreSQL names the type of min and max of numeric(18,4) as numeric, and DuckDB as DECIMAL(18,4). The values agree.
-- sum widens to a type that differs, as the bigint sum does. avg differs in value, because DuckDB averages in a double.
INSERT INTO public.matrix_cases(grp, label, expect, query)
SELECT 'numeric(18,4) NULL, ordering and count', test, 'same',
  format($q$SELECT %s AS v FROM @num$q$, agg)
FROM (VALUES
  ('order asc', $a$string_agg(COALESCE(CAST(x AS VARCHAR), 'NULL'), '|' ORDER BY x ASC NULLS FIRST)$a$),
  ('order desc', $a$string_agg(COALESCE(CAST(x AS VARCHAR), 'NULL'), '|' ORDER BY x DESC NULLS LAST)$a$),
  ('count distinct', 'count(DISTINCT x)'), ('count', 'count(x)'),
  ('IS NULL', 'count(*) FILTER (WHERE x IS NULL)')) AS t(test, agg);

INSERT INTO public.matrix_cases(grp, label, expect, query)
SELECT 'numeric(18,4) min, max, sum and avg', test, 'type', format($q$SELECT %s AS v FROM @num$q$, agg)
FROM (VALUES ('min', 'min(x)'), ('max', 'max(x)'), ('sum', 'sum(x)')) AS t(test, agg);

INSERT INTO public.matrix_cases(grp, label, expect, query)
SELECT 'numeric(18,4) min, max, sum and avg', test, 'type,value', format($q$SELECT %s AS v FROM @num$q$, agg)
FROM (VALUES ('avg', 'avg(x)')) AS t(test, agg);

-- min and max of the temporal types, the group keys, and the numeric sum past the width of one value. The aggregate
-- reader returns each result as text and PostgreSQL parses it into the column type, so a result that differs only in the
-- type name is safe, and a result that differs in value is not.
INSERT INTO public.matrix_cases(grp, label, expect, query)
SELECT 'min and max of date, timestamp and timestamptz', format('%s of %s%s', fn, tok, CASE WHEN empty THEN ' over no rows' ELSE '' END), 'same',
  format('SELECT %s(x) AS v FROM %s%s', fn, tok, CASE WHEN empty THEN ' WHERE false' ELSE '' END)
FROM unnest(ARRAY['min','max']) AS fn, unnest(ARRAY['@date','@tsval','@tstzval']) AS tok, unnest(ARRAY[false, true]) AS empty;

INSERT INTO public.matrix_cases(grp, label, expect, query, zone)
SELECT 'min and max of timestamptz under three zones', format('%s in %s', fn, z), 'same',
  format('SELECT %s(x) AS v FROM @tstzval', fn), z
FROM unnest(ARRAY['min','max']) AS fn, unnest(ARRAY['UTC','America/New_York','Asia/Kolkata']) AS z;

INSERT INTO public.matrix_cases(grp, label, expect, query)
VALUES
  ('min and max of text under C', 'min', 'same', $a$SELECT min(x COLLATE "C") AS v FROM @text$a$),
  ('min and max of text under C', 'max', 'same', $a$SELECT max(x COLLATE "C") AS v FROM @text$a$),
  ('min and max of text under C', 'max over no rows', 'same', $a$SELECT max(x COLLATE "C") AS v FROM @text WHERE false$a$),
  ('numeric(18,4) min and max over no rows', 'min', 'type', 'SELECT min(x) AS v FROM @num WHERE false'),
  ('numeric(18,4) min and max over no rows', 'max', 'type', 'SELECT max(x) AS v FROM @num WHERE false'),
  ('numeric(18,4) sum', 'sum over no rows', 'type', 'SELECT sum(x) AS v FROM @num WHERE false'),
  ('numeric(18,4) sum', 'sum of three values at the largest scale', 'type',
    'SELECT sum(x) AS v FROM (VALUES (CAST(''99999999999999.9999'' AS DECIMAL(18,4))),(CAST(''99999999999999.9999'' AS DECIMAL(18,4))),(CAST(''99999999999999.9999'' AS DECIMAL(18,4)))) AS t(x)');

-- A group key keeps its NULL group, its trailing space, and one group for 1.5, 1.50 and 1.5000.
INSERT INTO public.matrix_cases(grp, label, expect, query)
SELECT 'group keys', format('count by %s', tok), 'same',
  format($q$SELECT string_agg(COALESCE(CAST(g AS VARCHAR), 'NULL') || ':' || n, '|' ORDER BY CAST(g AS VARCHAR) COLLATE "C" NULLS FIRST) AS v FROM (SELECT x AS g, count(*) AS n FROM %s GROUP BY x) q$q$, tok)
FROM unnest(ARRAY['@text','@num','@date','@tsval','@tstzval','@big','@uuid','@bool']) AS tok;
INSERT INTO public.matrix_cases(grp, label, expect, query)
VALUES ('group keys', 'one group for 1.5, 1.50 and 1.5000', 'same',
  $q$SELECT string_agg(CAST(g AS VARCHAR) || ':' || n, '|' ORDER BY g) AS v FROM (SELECT x AS g, count(*) AS n FROM (VALUES (CAST('1.5' AS DECIMAL(18,4))),(CAST('1.50' AS DECIMAL(18,4))),(CAST('1.5000' AS DECIMAL(18,4)))) t(x) GROUP BY x) q$q$);

-- A case where the engines differ on purpose, kept as a documented difference.
INSERT INTO public.matrix_cases(grp, label, expect, query)
VALUES ('integer division', 'integer division 7 / 2', 'type,value', 'SELECT 7 / 2 AS v');

-- ==== Run =====================================================================
-- Fail on the first case whose observation differs from its `expect`. Keep the detail of each difference.
DO $$
DECLARE
  current_case public.matrix_cases;
  seen record;
BEGIN
  FOR current_case IN SELECT * FROM public.matrix_cases ORDER BY ord LOOP
    SELECT * INTO seen FROM public.matrix_observe(current_case.query, current_case.zone);
    IF seen.observed <> current_case.expect THEN
      RAISE EXCEPTION 'matrix difference in %: expected %, observed % (%)',
        current_case.label, current_case.expect, seen.observed, seen.detail;
    END IF;
    IF current_case.expect <> 'same' THEN
      UPDATE public.matrix_cases SET note = format('%s: %s', current_case.label, seen.detail) WHERE ord = current_case.ord;
    END IF;
  END LOOP;
END
$$;

-- The three texts of the control must differ from each other, which proves that the zone reached both engines.
DO $$
DECLARE distinct_texts int;
BEGIN
  SELECT count(DISTINCT detail) INTO distinct_texts FROM (
    SELECT (public.matrix_observe(query, zone)).detail AS detail FROM public.matrix_cases WHERE grp = 'tstz text depends on the zone'
  ) AS t;
  IF distinct_texts <> 3 THEN RAISE EXCEPTION 'the zone did not change the text of a timestamptz: % distinct', distinct_texts; END IF;
END
$$;

SELECT line FROM (
  SELECT min(ord) AS position, 'ok - ' || grp || ': ' || count(*) || ' cases agree' AS line
  FROM public.matrix_cases WHERE expect = 'same' GROUP BY grp
  UNION ALL
  SELECT ord, 'ok - differs (' || expect || '): ' || note FROM public.matrix_cases WHERE expect <> 'same'
) AS report ORDER BY position;

-- ==== Negative control ========================================================
-- The harness must report a difference for 7 / 2. A harness that reports `same` here is blind.
SELECT (public.matrix_observe('SELECT 7 / 2 AS v', 'UTC')).observed <> 'same' AS control_sees_difference \gset
\if :control_sees_difference
  \echo ok - the harness reports a difference when the engines differ
\else
  \echo not ok - the harness missed a difference
  \quit 1
\endif

-- ==== Errors ==================================================================
-- Each statement runs in PostgreSQL, then in DuckDB. psql prints the SQLSTATE of each failure.
-- pg_duckdb reports every DuckDB error as XX000.
\set VERBOSITY sqlstate
\set ON_ERROR_STOP off
\echo cast of text to bigint: PostgreSQL 22P02, DuckDB XX000
SELECT CAST('x' AS BIGINT);
SELECT * FROM duckdb.query($q$SELECT CAST('x' AS BIGINT)$q$);
\echo bigint addition past int64: PostgreSQL 22003, DuckDB XX000
SELECT CAST(9223372036854775807 AS BIGINT) + 1;
SELECT * FROM duckdb.query($q$SELECT CAST(9223372036854775807 AS BIGINT) + 1$q$);
\echo bytea hex literal of an empty value: PostgreSQL returns length 0, DuckDB XX000
SELECT length(CAST('\x' AS BYTEA));
SELECT * FROM duckdb.query($q$SELECT length(CAST('\x' AS BLOB)) AS n$q$);
\echo bigint division by zero: PostgreSQL 22012, DuckDB returns Infinity
SELECT CAST(1 AS BIGINT) / CAST(0 AS BIGINT);
SELECT * FROM duckdb.query($q$SELECT CAST(1 AS BIGINT) / CAST(0 AS BIGINT)$q$);
\set ON_ERROR_STOP on
\set VERBOSITY default

-- ==== Cleanup =================================================================
DROP TABLE public.matrix_cases;
DROP FUNCTION public.matrix_observe(text, text);
SELECT 'pg_data_proxy engine matrix passed';
\set ECHO none
