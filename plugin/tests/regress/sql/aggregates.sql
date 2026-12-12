\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on

-- =============================================================================
-- aggregates: which aggregate queries the reader computes, and which stay local.
--
-- Proves:
--   * count, sum, avg, min and max over a bigint column, with or without GROUP BY on a
--     bigint or boolean key, go to the aggregate reader. PostgreSQL adds no Aggregate node.
--   * The results equal the native table, including NULL groups, int64 overflow-adjacent
--     values and count(whole row) of a row whose fields are all NULL.
--   * These stay local: DISTINCT, FILTER, HAVING, ROLLUP, float arguments and text arguments other than count,
--     expressions, a join, a subquery, a local WHERE and an outer-join count.
--   * The request encodes group keys first, then aggregates, in the written order.
--   * A malformed aggregate result fails with 42804 or 22P02. A timeout cancels with 57014.
--   * Planning never runs the aggregate reader. Rescans keep every row.
--
-- Needs:  only the extension. No application, no DuckDB.
-- Output: each `ok - ...` line in expected/aggregates.out is one passed group of checks.
-- Reading: `assert_aggregate(projection, suffix, remote)` compares the result with the
--         native table and requires an Aggregate node only when `remote` is false.
-- =============================================================================

-- Silence query output. \echo labels still print, because \echo ignores \o.
\o /dev/null
SET client_min_messages = warning;

-- ==== Fixture =================================================================
CREATE EXTENSION pg_data_proxy;
CREATE SERVER proxy_aggregates FOREIGN DATA WRAPPER pg_data_proxy;
CREATE TABLE public.aggregate_reference(id bigint, flag boolean, label text, amount numeric, ratio double precision);
INSERT INTO public.aggregate_reference VALUES
  (1,true,'a',1.25,1.25),(2,true,'b',2.50,2.50),(3,false,'c',3.75,3.75),
  (NULL,false,'null',NULL,NULL),(NULL,NULL,'null-group',NULL,NULL),
  ('9223372036854775807',true,'max',0,0),('9223372036854775807',true,'max2',0,0);

-- Reader: complete rows, for the queries that PostgreSQL aggregates locally.
CREATE FUNCTION data_proxy.aggregate_rows(jsonb)
RETURNS SETOF public.aggregate_reference LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog AS 'SELECT * FROM public.aggregate_reference';

-- Aggregate reader: computes the requested aggregates over the native table.
-- It records the request in test.aggregate_request.
CREATE FUNCTION data_proxy.aggregate_results(request jsonb) RETURNS TABLE(result text[])
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE item jsonb; fields text[] := ARRAY[]::text[]; groups text[] := ARRAY[]::text[];
BEGIN
  PERFORM set_config('test.aggregate_request',request::text,false);
  FOR item IN SELECT jsonb_array_elements(request -> 'group_by') LOOP
    fields := array_append(fields,format('%I::text',item ->> 'column'));
    groups := array_append(groups,format('%I',item ->> 'column'));
  END LOOP;
  FOR item IN SELECT jsonb_array_elements(request -> 'aggregates') LOOP
    fields := array_append(fields,format('%s(%s)::text',item ->> 'function',
      CASE WHEN item ? 'column' THEN format('%I',item ->> 'column') ELSE '*' END));
  END LOOP;
  RETURN QUERY EXECUTE 'SELECT ARRAY[' || array_to_string(fields,',') || '] FROM public.aggregate_reference' ||
    CASE WHEN cardinality(groups)=0 THEN '' ELSE ' GROUP BY ' || array_to_string(groups,',') END;
END
$$;
CREATE FOREIGN TABLE public.fdw_aggregates(id bigint, flag boolean, label text, amount numeric, ratio double precision)
SERVER proxy_aggregates OPTIONS (read_function 'data_proxy.aggregate_rows',aggregate_function 'data_proxy.aggregate_results',aggregation 'true');

-- Helper: compare the result with the native table, and check where PostgreSQL aggregates.
CREATE FUNCTION data_proxy.assert_aggregate(projection text, suffix text, remote boolean) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE query text; actual jsonb; expected jsonb; plan jsonb;
BEGIN
  query := 'SELECT ' || projection || ' FROM public.fdw_aggregates ' || suffix;
  EXECUTE 'SELECT jsonb_agg(to_jsonb(r)) FROM (' || query || ') r' INTO actual;
  EXECUTE 'SELECT jsonb_agg(to_jsonb(r)) FROM (' || replace(replace(query,'public.fdw_aggregates','public.aggregate_reference'),'fdw_aggregates.*','aggregate_reference.*') || ') r' INTO expected;
  IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION 'aggregate mismatch: % versus %',actual,expected; END IF;
  EXECUTE 'EXPLAIN (FORMAT JSON) ' || query INTO plan;
  IF jsonb_path_exists(plan,'$.** ? (@."Node Type" == "Aggregate")') = remote THEN
    RAISE EXCEPTION 'incorrect aggregate placement: %',plan;
  END IF;
END
$$;

-- ==== Check: aggregates that the reader computes ==============================
SELECT data_proxy.assert_aggregate('count(*),count(id),sum(id),avg(id),min(id),max(id)','',true);
SELECT data_proxy.assert_aggregate('count(fdw_aggregates.*),count(*),count(id),sum(id)','',true);
SELECT data_proxy.assert_aggregate('flag,count(fdw_aggregates.*),sum(id)','GROUP BY flag ORDER BY flag NULLS LAST',true);
\echo ok - count, sum, avg, min and max, with and without GROUP BY, go to the aggregate reader

-- ==== Check: every pushed type and function pair ===============================
-- A typed table with NULLs, duplicates and a NULL group, an empty table, and a table with only NULL rows. Each case runs over the
-- foreign table and its native twin. The rows must be equal, and PostgreSQL must add an Aggregate node exactly when the case
-- stays local.
CREATE TABLE public.typed_data(id bigint, day date, stamp timestamp, at timestamptz, code text COLLATE "C", label text,
  amount numeric(18,4), wide numeric(30,2));
INSERT INTO public.typed_data VALUES
  (1, '2024-01-01', '2024-01-01 10:00:00.000001', '2024-01-01 10:00:00+00', 'a', 'a', 1.5000, 1.50),
  (2, '2024-02-29', '2024-02-29 00:00:00', '2024-03-10 07:30:00+00', 'a ', 'a ', -12.0001, 2.25),
  (3, NULL, NULL, NULL, NULL, NULL, NULL, NULL),
  (7, '2024-03-01', '2024-03-01 00:00:00', '2024-03-01 00:00:00+00', 'z', 'z', 12.3456, 12.35),
  (NULL, '2024-01-01', '2024-01-01 10:00:00.000001', '2024-01-01 10:00:00+00', 'a', 'a', 1.5000, 1.50),
  (1, '9999-12-31', '9999-12-31 23:59:59.999999', '2026-11-01 06:30:00+00', '', '', 99999999999999.9999, 3.00),
  (2, '1970-01-01', '1970-01-01 00:00:00', '1970-01-01 00:00:00+00', 'it''s', 'it''s', 0.0000, NULL);
CREATE TABLE public.typed_empty (LIKE public.typed_data);
CREATE TABLE public.typed_nulls (LIKE public.typed_data);
INSERT INTO public.typed_nulls VALUES (NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL), (NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL);

-- Aggregate reader: it computes the aggregates over the table that the foreign table name selects.
CREATE FUNCTION data_proxy.typed_results(request jsonb, source regclass) RETURNS TABLE(result text[])
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
DECLARE item jsonb; fields text[] := ARRAY[]::text[]; groups text[] := ARRAY[]::text[];
BEGIN
  PERFORM set_config('test.aggregate_request', request::text, false);
  FOR item IN SELECT jsonb_array_elements(request -> 'group_by') LOOP
    fields := array_append(fields, format('%I::text', item ->> 'column'));
    groups := array_append(groups, format('%I', item ->> 'column'));
  END LOOP;
  FOR item IN SELECT jsonb_array_elements(request -> 'aggregates') LOOP
    fields := array_append(fields, format('%s(%s)::text', item ->> 'function',
      CASE WHEN item ? 'column' THEN format('%I', item ->> 'column') ELSE '*' END));
  END LOOP;
  RETURN QUERY EXECUTE 'SELECT ARRAY[' || array_to_string(fields, ',') || '] FROM ' || source
    || CASE WHEN cardinality(groups) = 0 THEN '' ELSE ' GROUP BY ' || array_to_string(groups, ',') END;
END
$$;
CREATE FUNCTION data_proxy.typed_rows(request jsonb) RETURNS SETOF public.typed_data LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog AS 'SELECT * FROM public.typed_data';
CREATE FUNCTION data_proxy.typed_no_rows(request jsonb) RETURNS SETOF public.typed_data LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog AS 'SELECT * FROM public.typed_empty';
CREATE FUNCTION data_proxy.typed_null_rows(request jsonb) RETURNS SETOF public.typed_data LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog AS 'SELECT * FROM public.typed_nulls';
CREATE FUNCTION data_proxy.typed_full(request jsonb) RETURNS TABLE(result text[]) LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog AS 'SELECT * FROM data_proxy.typed_results(request, ''public.typed_data''::regclass)';
CREATE FUNCTION data_proxy.typed_none(request jsonb) RETURNS TABLE(result text[]) LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog AS 'SELECT * FROM data_proxy.typed_results(request, ''public.typed_empty''::regclass)';
CREATE FUNCTION data_proxy.typed_only_nulls(request jsonb) RETURNS TABLE(result text[]) LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog AS 'SELECT * FROM data_proxy.typed_results(request, ''public.typed_nulls''::regclass)';
CREATE FOREIGN TABLE public.fdw_typed_data(id bigint, day date, stamp timestamp, at timestamptz, code text COLLATE "C", label text,
  amount numeric(18,4), wide numeric(30,2))
SERVER proxy_aggregates OPTIONS (read_function 'data_proxy.typed_rows', aggregate_function 'data_proxy.typed_full', aggregation 'true');
CREATE FOREIGN TABLE public.fdw_typed_empty(id bigint, day date, stamp timestamp, at timestamptz, code text COLLATE "C", label text,
  amount numeric(18,4), wide numeric(30,2))
SERVER proxy_aggregates OPTIONS (read_function 'data_proxy.typed_no_rows', aggregate_function 'data_proxy.typed_none', aggregation 'true');
CREATE FOREIGN TABLE public.fdw_typed_nulls(id bigint, day date, stamp timestamp, at timestamptz, code text COLLATE "C", label text,
  amount numeric(18,4), wide numeric(30,2))
SERVER proxy_aggregates OPTIONS (read_function 'data_proxy.typed_null_rows', aggregate_function 'data_proxy.typed_only_nulls', aggregation 'true');

-- Helper: run a projection over a foreign table and its twin, compare the rows, and check where PostgreSQL aggregates.
CREATE FUNCTION data_proxy.assert_typed(subject text, projection text, suffix text, remote boolean) RETURNS void
LANGUAGE plpgsql AS $$
DECLARE query text := format('SELECT %s FROM public.fdw_typed_%s %s', projection, subject, suffix); actual jsonb; expected jsonb; plan jsonb;
BEGIN
  EXECUTE 'SELECT coalesce(jsonb_agg(to_jsonb(r) ORDER BY to_jsonb(r)::text), ''[]'') FROM (' || query || ') r' INTO actual;
  EXECUTE 'SELECT coalesce(jsonb_agg(to_jsonb(r) ORDER BY to_jsonb(r)::text), ''[]'') FROM (' || replace(query, 'fdw_typed_', 'typed_') || ') r' INTO expected;
  IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION '% on %: % versus %', projection, subject, actual, expected; END IF;
  EXECUTE 'EXPLAIN (FORMAT JSON) ' || query INTO plan;
  IF jsonb_path_exists(plan, '$.** ? (@."Node Type" == "Aggregate")') = remote THEN
    RAISE EXCEPTION 'incorrect placement of % on %: %', projection, subject, plan;
  END IF;
END
$$;

-- Each pair that pushes runs over data, no rows and only NULL rows. The twins of the empty and NULL tables are typed_empty and typed_nulls.
DO $$
DECLARE subject text; projection text;
BEGIN
  FOREACH subject IN ARRAY ARRAY['data', 'empty', 'nulls'] LOOP
    FOREACH projection IN ARRAY ARRAY[
      'min(day), max(day), count(day)', 'min(stamp), max(stamp)', 'min(at), max(at)', 'min(code), max(code), count(code)', 'count(label)',
      'min(amount), max(amount), sum(amount), avg(amount), count(amount)', 'sum(id), avg(id), min(id), max(id)'] LOOP
      PERFORM data_proxy.assert_typed(subject, projection, '', true);
    END LOOP;
  END LOOP;
END
$$;
\echo ok - min, max, sum, avg and count of each pushed type equal the native result over data, no rows and only NULL rows

-- Group keys keep the NULL group, the trailing space, and one group for equal values.
DO $$
DECLARE projection text; suffix text;
BEGIN
  FOREACH projection IN ARRAY ARRAY['code, count(*)', 'label, count(*), min(amount)', 'amount, count(*)', 'day, count(*), max(stamp)',
    'at, count(*)', 'stamp, count(*), min(at)', 'id, label, count(*)'] LOOP
    PERFORM data_proxy.assert_typed('data', projection, 'GROUP BY ' || split_part(projection, ',', 1) ||
      CASE WHEN projection LIKE 'id, label%' THEN ', label' ELSE '' END, true);
  END LOOP;
  PERFORM data_proxy.assert_typed('nulls', 'code, count(*)', 'GROUP BY code', true);
  PERFORM data_proxy.assert_typed('empty', 'code, count(*)', 'GROUP BY code', true);
END
$$;
\echo ok - group keys of text, numeric, date, timestamp and timestamptz keep the NULL group and the trailing space

-- The pairs that stay local still return the native result, and PostgreSQL aggregates them.
DO $$
DECLARE subject text; projection text;
BEGIN
  FOREACH subject IN ARRAY ARRAY['data', 'empty', 'nulls'] LOOP
    FOREACH projection IN ARRAY ARRAY['min(label), max(label)', 'sum(wide), avg(wide)', 'min(wide), count(wide)'] LOOP
      PERFORM data_proxy.assert_typed(subject, projection, '', false);
    END LOOP;
  END LOOP;
END
$$;
\echo ok - min and max of text under the default collation, and numeric(30,2) aggregates, stay local and equal the native result

-- ==== Check: aggregates that stay local =======================================
SELECT data_proxy.assert_aggregate('count(DISTINCT fdw_aggregates.*)','',false);
SELECT data_proxy.assert_aggregate('count(fdw_aggregates.*) FILTER(WHERE flag)','',false);
SELECT data_proxy.assert_aggregate('count(fdw_aggregates.*)','WHERE length(label)>0',false);
SELECT data_proxy.assert_aggregate('count(ROW(id,flag))','',false);
SELECT data_proxy.assert_aggregate('flag,count(*),count(id),sum(id),avg(id),min(id),max(id)','GROUP BY flag ORDER BY flag NULLS LAST',true);
\echo ok - DISTINCT, FILTER, a local WHERE and ROW() counts stay local

-- ==== Check: the allowlist comes from the catalog =============================
-- A user aggregate named sum is not the built-in sum, so the aggregate stays in PostgreSQL. The test calls it with its
-- schema, because a plain sum(id) still finds the built-in one first.
CREATE FUNCTION public.aggregate_sum_state(bigint, bigint) RETURNS bigint LANGUAGE sql IMMUTABLE AS 'SELECT coalesce($1, 0) + (coalesce($2, 0) % 1000)';
CREATE AGGREGATE public.sum(bigint) (SFUNC = public.aggregate_sum_state, STYPE = bigint);
SELECT data_proxy.assert_aggregate('public.sum(id)', '', false);
SELECT data_proxy.assert_aggregate('pg_catalog.sum(id)', '', true);
DROP AGGREGATE public.sum(bigint);
DROP FUNCTION public.aggregate_sum_state(bigint, bigint);
\echo ok - a user aggregate named sum stays local, and the built-in sum is pushed

-- A grouping key under a user equality operator. ORDER BY ... USING a user operator of a btree class makes PostgreSQL group
-- by the equality of that class, and DuckDB groups by bytes. So the group must stay local and equal the native result.
CREATE FUNCTION public.group_ci_eq(text, text) RETURNS boolean LANGUAGE sql IMMUTABLE AS 'SELECT lower($1) = lower($2)';
CREATE FUNCTION public.group_ci_lt(text, text) RETURNS boolean LANGUAGE sql IMMUTABLE AS 'SELECT lower($1) < lower($2)';
CREATE FUNCTION public.group_ci_le(text, text) RETURNS boolean LANGUAGE sql IMMUTABLE AS 'SELECT lower($1) <= lower($2)';
CREATE FUNCTION public.group_ci_gt(text, text) RETURNS boolean LANGUAGE sql IMMUTABLE AS 'SELECT lower($1) > lower($2)';
CREATE FUNCTION public.group_ci_ge(text, text) RETURNS boolean LANGUAGE sql IMMUTABLE AS 'SELECT lower($1) >= lower($2)';
CREATE FUNCTION public.group_ci_cmp(text, text) RETURNS integer LANGUAGE sql IMMUTABLE AS
  'SELECT CASE WHEN lower($1) < lower($2) THEN -1 WHEN lower($1) > lower($2) THEN 1 ELSE 0 END';
CREATE OPERATOR public.=== (LEFTARG = text, RIGHTARG = text, FUNCTION = public.group_ci_eq, COMMUTATOR = OPERATOR(public.===));
CREATE OPERATOR public.<<< (LEFTARG = text, RIGHTARG = text, FUNCTION = public.group_ci_lt);
CREATE OPERATOR public.<<= (LEFTARG = text, RIGHTARG = text, FUNCTION = public.group_ci_le);
CREATE OPERATOR public.>>> (LEFTARG = text, RIGHTARG = text, FUNCTION = public.group_ci_gt);
CREATE OPERATOR public.>>= (LEFTARG = text, RIGHTARG = text, FUNCTION = public.group_ci_ge);
CREATE OPERATOR CLASS public.group_ci_ops FOR TYPE text USING btree AS
  OPERATOR 1 public.<<<, OPERATOR 2 public.<<=, OPERATOR 3 public.===, OPERATOR 4 public.>>=, OPERATOR 5 public.>>>,
  FUNCTION 1 public.group_ci_cmp(text, text);
SELECT data_proxy.assert_aggregate('label, count(*)', 'GROUP BY label ORDER BY label USING OPERATOR(public.<<<)', false);
DROP OPERATOR CLASS public.group_ci_ops USING btree;
DROP OPERATOR public.===(text, text), public.<<<(text, text), public.<<=(text, text), public.>>>(text, text), public.>>=(text, text);
DROP FUNCTION public.group_ci_eq(text, text), public.group_ci_lt(text, text), public.group_ci_le(text, text),
  public.group_ci_gt(text, text), public.group_ci_ge(text, text), public.group_ci_cmp(text, text);
\echo ok - a group key under a user equality operator stays local and equals the native result

-- ==== Check: the encoded request ==============================================
-- A grouped request lists keys then aggregates, and an ungrouped one sends an empty group list.
DO $$
DECLARE
  request jsonb;
BEGIN
  EXECUTE 'SELECT flag, count(*), sum(id) FROM public.fdw_aggregates GROUP BY flag';
  request := current_setting('test.aggregate_request')::jsonb;
  IF request IS DISTINCT FROM '{"operation":"aggregate","version":4,"group_by":[{"column":"flag","type":"boolean"}],"aggregates":[{"function":"count"},{"function":"sum","column":"id","type":"bigint"}]}'::jsonb THEN
    RAISE EXCEPTION 'grouped aggregate request changed: %', request;
  END IF;
  EXECUTE 'SELECT count(*), avg(id), min(id), max(id), count(flag) FROM public.fdw_aggregates';
  request := current_setting('test.aggregate_request')::jsonb;
  IF request IS DISTINCT FROM '{"operation":"aggregate","version":4,"group_by":[],"aggregates":[{"function":"count"},{"function":"avg","column":"id","type":"bigint"},{"function":"min","column":"id","type":"bigint"},{"function":"max","column":"id","type":"bigint"},{"function":"count","column":"flag","type":"boolean"}]}'::jsonb THEN
    RAISE EXCEPTION 'ungrouped aggregate request changed: %', request;
  END IF;
  -- A bigint group key and a Boolean group key travel together in the order written.
  EXECUTE 'SELECT id, flag, count(*) FROM public.fdw_aggregates GROUP BY id, flag';
  request := current_setting('test.aggregate_request')::jsonb;
  IF request -> 'group_by' IS DISTINCT FROM '[{"column":"id","type":"bigint"},{"column":"flag","type":"boolean"}]'::jsonb THEN
    RAISE EXCEPTION 'two-key aggregate request changed: %', request;
  END IF;
END
$$;
\echo ok - the request lists group keys, then aggregates, in the written order

-- ==== Check: more shapes ======================================================
SELECT data_proxy.assert_aggregate('flag,count(*)','GROUP BY flag ORDER BY count(*) DESC,flag NULLS LAST LIMIT 1 OFFSET 1',true);
SELECT data_proxy.assert_aggregate('flag,count(*)','GROUP BY flag HAVING count(*)>1 ORDER BY flag NULLS LAST',false);
SELECT data_proxy.assert_aggregate('label,count(*)','GROUP BY label ORDER BY label COLLATE "C"',false);
SELECT data_proxy.assert_aggregate('sum(ratio),avg(ratio)','',false);
SELECT data_proxy.assert_aggregate('count(DISTINCT id)','',false);
SELECT data_proxy.assert_aggregate('count(*) FILTER(WHERE flag)','',false);
SELECT data_proxy.assert_aggregate('sum(id)','WHERE length(label)>0',false);
SELECT data_proxy.assert_aggregate('sum(id)','WHERE id>0 AND length(label)>0',false);
SELECT data_proxy.assert_aggregate('sum(id+0)','',false);
SELECT data_proxy.assert_aggregate('count(id ORDER BY id)','',false);
SELECT data_proxy.assert_aggregate('flag,count(*)','GROUP BY ROLLUP(flag) ORDER BY GROUPING(flag),flag NULLS LAST',false);
SELECT data_proxy.assert_aggregate('count(*)','JOIN public.aggregate_reference r ON r.id=public.fdw_aggregates.id',false);
\echo ok - ordering and LIMIT go remote. HAVING, a text key with a COLLATE clause, floats, DISTINCT, expressions, ROLLUP and joins stay local

-- ==== Check: rescan ===========================================================
-- Upper scans must rebuild aggregate carriers when PostgreSQL rescans them.
SET enable_material=off;
DO $$
DECLARE total numeric;
BEGIN
  SELECT sum(n) INTO total FROM generate_series(1,2) outer_rows
  CROSS JOIN LATERAL (SELECT count(*) AS n FROM public.fdw_aggregates OFFSET outer_rows*0) inner_rows;
  IF total<>14 THEN RAISE EXCEPTION 'aggregate rescan lost rows: %',total; END IF;
END
$$;
\echo ok - an aggregate rescan keeps every row
RESET enable_material;

-- ==== Check: whole-row counts and NULL rows ===================================
-- A non-null composite can contain only NULL fields and must still count.
INSERT INTO public.aggregate_reference VALUES (NULL,NULL,NULL,NULL,NULL);
SELECT data_proxy.assert_aggregate('count(fdw_aggregates.*),count(*),count(id),count(flag)','',true);
SELECT data_proxy.assert_aggregate('count(fdw_aggregates.*),count(label)','',true);
DO $$
DECLARE n bigint; all_rows bigint; nonnull_rows bigint; actual bigint; expected bigint; plan jsonb;
  query text := 'SELECT count(b.*) FROM (VALUES (1::bigint),(999::bigint)) a(k) LEFT JOIN public.fdw_aggregates b ON a.k=b.id';
BEGIN
  SELECT count(t.*),count(*),count(t.id) INTO n,all_rows,nonnull_rows FROM public.fdw_aggregates t;
  IF n<>8 OR all_rows<>8 OR nonnull_rows<>5 THEN RAISE EXCEPTION 'whole-row count confused NULL fields with a NULL row'; END IF;
  EXECUTE query INTO actual;
  EXECUTE replace(query,'public.fdw_aggregates','public.aggregate_reference') INTO expected;
  IF actual<>1 OR actual IS DISTINCT FROM expected THEN RAISE EXCEPTION 'count included an unmatched outer-join row'; END IF;
  EXECUTE 'EXPLAIN (FORMAT JSON) ' || query INTO plan;
  IF NOT jsonb_path_exists(plan,'$.** ? (@."Node Type" == "Aggregate")')
    OR jsonb_path_exists(plan,'$.** ? (@."pg_data_proxy aggregation" == "DuckDB; complete groups")') THEN
    RAISE EXCEPTION 'outer-join aggregate must remain local';
  END IF;
  query:='SELECT count(s.*) FROM (SELECT id FROM public.fdw_aggregates OFFSET 0) s';
  EXECUTE query INTO actual;
  EXECUTE replace(query,'public.fdw_aggregates','public.aggregate_reference') INTO expected;
  IF actual<>8 OR actual IS DISTINCT FROM expected THEN RAISE EXCEPTION 'subquery whole-row count changed'; END IF;
  EXECUTE 'EXPLAIN (FORMAT JSON) ' || query INTO plan;
  IF NOT jsonb_path_exists(plan,'$.** ? (@."Node Type" == "Aggregate")')
    OR jsonb_path_exists(plan,'$.** ? (@."pg_data_proxy aggregation" == "DuckDB; complete groups")') THEN
    RAISE EXCEPTION 'subquery aggregate must remain local';
  END IF;
END
$$;

\echo ok - a row with only NULL fields counts, an unmatched outer-join row does not, and both stay local

-- ==== Check: malformed results and cancel =====================================
-- Malformed carriers and cancellation must release upper-scan resources.
CREATE FUNCTION data_proxy.bad_aggregate(request jsonb) RETURNS TABLE(result text[])
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=pg_catalog AS $$
BEGIN
  CASE current_setting('test.aggregate_failure',true)
    WHEN 'null' THEN result:=NULL;
    WHEN 'width' THEN result:=ARRAY['1'];
    WHEN 'dimensions' THEN result:=ARRAY[['1','0']];
    WHEN 'square' THEN result:=ARRAY[['1'],['0']];
    WHEN 'invalid' THEN result:=ARRAY['not-an-integer','0'];
    WHEN 'slow' THEN PERFORM pg_sleep(10); result:=ARRAY['0','0'];
    WHEN 'planning-error' THEN RAISE EXCEPTION 'aggregate reader executed during planning';
  END CASE;
  RETURN NEXT;
END
$$;

-- Helper: require an exact SQLSTATE from an upper scan.
CREATE FUNCTION data_proxy.aggregate_error(command text, expected text) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  BEGIN EXECUTE command;
  EXCEPTION WHEN OTHERS THEN IF SQLSTATE=expected THEN RETURN; END IF; RAISE;
  END;
  RAISE EXCEPTION 'expected aggregate error %',expected;
END
$$;
ALTER FOREIGN TABLE public.fdw_aggregates OPTIONS (SET aggregate_function 'data_proxy.bad_aggregate');
SET test.aggregate_failure='planning-error';
EXPLAIN (FORMAT JSON) SELECT count(*),sum(id) FROM public.fdw_aggregates;
\echo ok - planning does not run the aggregate reader
SET test.aggregate_failure='null';
SELECT data_proxy.aggregate_error('SELECT count(*),sum(id) FROM public.fdw_aggregates','42804');
SET test.aggregate_failure='width';
SELECT data_proxy.aggregate_error('SELECT count(*),sum(id) FROM public.fdw_aggregates','42804');
SET test.aggregate_failure='dimensions';
SELECT data_proxy.aggregate_error('SELECT count(*),sum(id) FROM public.fdw_aggregates','42804');
SET test.aggregate_failure='square';
SELECT data_proxy.aggregate_error('SELECT count(*),sum(id) FROM public.fdw_aggregates','42804');
SET test.aggregate_failure='invalid';
SELECT data_proxy.aggregate_error('SELECT count(*),sum(id) FROM public.fdw_aggregates','22P02');
\echo ok - a NULL, a short, a 2-D and a non-integer result raise 42804, 42804, 42804 and 22P02
-- An invalid integer in the aggregate result raises the error of a native cast. The error has no context line for the
-- column, because the generated statement converts the whole row at once.
DO $$
DECLARE native text; actual text;
BEGIN
  BEGIN PERFORM 'not-an-integer'::bigint; EXCEPTION WHEN OTHERS THEN native := SQLSTATE || ' ' || SQLERRM; END;
  BEGIN PERFORM count(*), sum(id) FROM public.fdw_aggregates; EXCEPTION WHEN OTHERS THEN actual := SQLSTATE || ' ' || SQLERRM; END;
  IF actual IS DISTINCT FROM native THEN
    RAISE EXCEPTION 'aggregate conversion error % differs from the native error %', actual, native;
  END IF;
END
$$;
\echo ok - a failed aggregate conversion raises the error of a native cast
SET test.aggregate_failure='slow';
SET statement_timeout='100ms';
\set VERBOSITY sqlstate
\set ON_ERROR_STOP off
\echo expect SQLSTATE 57014 (query_canceled) from the slow aggregate reader:
SELECT count(*),sum(id) FROM public.fdw_aggregates;
\set ON_ERROR_STOP on
\set VERBOSITY default
RESET statement_timeout;
ALTER FOREIGN TABLE public.fdw_aggregates OPTIONS (SET aggregate_function 'data_proxy.aggregate_results');
SELECT data_proxy.assert_aggregate('count(*),sum(id)','',true);
\echo ok - the backend aggregates again after an error and a cancel
DROP FUNCTION data_proxy.bad_aggregate(jsonb),data_proxy.aggregate_error(text,text);

-- ==== Check: aggregation off, and an empty table ==============================
ALTER FOREIGN TABLE public.fdw_aggregates OPTIONS (SET aggregation 'false');
SELECT data_proxy.assert_aggregate('count(*)','',false);
SELECT data_proxy.assert_aggregate('count(fdw_aggregates.*)','',false);
\echo ok - with aggregation false, PostgreSQL aggregates locally
TRUNCATE public.aggregate_reference;
ALTER FOREIGN TABLE public.fdw_aggregates OPTIONS (SET aggregation 'true');
SELECT data_proxy.assert_aggregate('count(fdw_aggregates.*),count(*),count(id)','',true);
DO $$ BEGIN
  IF (SELECT count(t.*) FROM public.fdw_aggregates t)<>0 THEN RAISE EXCEPTION 'empty whole-row count is not zero'; END IF;
END $$;
\echo ok - an empty table counts 0 rows through the aggregate reader

-- ==== Check: a foreign table as a partition ===================================
-- The aggregate path accepts only a base relation, so an aggregate over a partitioned table that holds a foreign
-- partition and a local partition must run in PostgreSQL, over the rows of both, and equal the native result.
TRUNCATE public.aggregate_reference;
INSERT INTO public.aggregate_reference VALUES (1,true,'a',1.25,1.25),(2,true,'b',2.50,2.50),(3,false,'c',3.75,3.75);
CREATE TABLE public.partition_parent(id bigint, flag boolean, label text, amount numeric, ratio double precision) PARTITION BY RANGE (id);
CREATE FOREIGN TABLE public.partition_foreign PARTITION OF public.partition_parent FOR VALUES FROM (0) TO (100)
SERVER proxy_aggregates OPTIONS (read_function 'data_proxy.aggregate_rows', aggregate_function 'data_proxy.aggregate_results', aggregation 'true');
CREATE TABLE public.partition_local PARTITION OF public.partition_parent FOR VALUES FROM (100) TO (200);
INSERT INTO public.partition_local VALUES (100, true, 'z', 9, 9);
DO $$
DECLARE actual jsonb; expected jsonb; plan jsonb;
BEGIN
  SELECT to_jsonb(r) INTO actual FROM (SELECT count(*) AS n, sum(id) AS total, max(label) AS last FROM public.partition_parent) r;
  SELECT to_jsonb(r) INTO expected FROM (SELECT count(*) AS n, sum(id) AS total, max(label) AS last
    FROM (SELECT id, label FROM public.aggregate_reference UNION ALL SELECT id, label FROM public.partition_local) u) r;
  IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION 'partition aggregate differs: % versus %', actual, expected; END IF;
  SELECT jsonb_agg(to_jsonb(r) ORDER BY flag) INTO actual FROM (SELECT flag, count(*) AS n FROM public.partition_parent GROUP BY flag) r;
  SELECT jsonb_agg(to_jsonb(r) ORDER BY flag) INTO expected FROM (SELECT flag, count(*) AS n
    FROM (SELECT flag FROM public.aggregate_reference UNION ALL SELECT flag FROM public.partition_local) u GROUP BY flag) r;
  IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION 'partition group differs: % versus %', actual, expected; END IF;
  EXECUTE 'EXPLAIN (FORMAT JSON) SELECT count(*), sum(id) FROM public.partition_parent' INTO plan;
  IF NOT jsonb_path_exists(plan, '$.** ? (@."Node Type" == "Aggregate")') THEN
    RAISE EXCEPTION 'the aggregate over a partitioned table did not stay in PostgreSQL: %', plan;
  END IF;
END
$$;
DROP TABLE public.partition_parent;
\echo ok - an aggregate over a foreign partition and a local partition runs in PostgreSQL and equals the native result

-- ==== Cleanup =================================================================
DROP FUNCTION data_proxy.assert_aggregate(text,text,boolean);
DROP FUNCTION data_proxy.assert_typed(text,text,text,boolean);
DROP FOREIGN TABLE public.fdw_typed_data, public.fdw_typed_empty, public.fdw_typed_nulls;
DROP FUNCTION data_proxy.typed_full(jsonb), data_proxy.typed_none(jsonb), data_proxy.typed_only_nulls(jsonb),
  data_proxy.typed_rows(jsonb), data_proxy.typed_no_rows(jsonb), data_proxy.typed_null_rows(jsonb), data_proxy.typed_results(jsonb, regclass);
DROP TABLE public.typed_data, public.typed_empty, public.typed_nulls;
DROP FOREIGN TABLE public.fdw_aggregates;
DROP FUNCTION data_proxy.aggregate_results(jsonb),data_proxy.aggregate_rows(jsonb);
DROP TABLE public.aggregate_reference;
DROP SERVER proxy_aggregates;
DROP EXTENSION pg_data_proxy;
\o
SELECT 'pg_data_proxy aggregate paths passed';
