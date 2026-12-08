\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages = warning;
CREATE EXTENSION pg_data_proxy;
CREATE SERVER proxy_aggregates FOREIGN DATA WRAPPER pg_data_proxy;
CREATE TABLE public.aggregate_reference(id bigint, flag boolean, label text, amount numeric, ratio double precision);
INSERT INTO public.aggregate_reference VALUES
  (1,true,'a',1.25,1.25),(2,true,'b',2.50,2.50),(3,false,'c',3.75,3.75),
  (NULL,false,'null',NULL,NULL),(NULL,NULL,'null-group',NULL,NULL),
  ('9223372036854775807',true,'max',0,0),('9223372036854775807',true,'max2',0,0);

-- Supply complete rows when PostgreSQL must keep aggregation local.
CREATE FUNCTION data_proxy.aggregate_rows(jsonb)
RETURNS SETOF public.aggregate_reference LANGUAGE sql STABLE SECURITY DEFINER
SET search_path = pg_catalog AS 'SELECT * FROM public.aggregate_reference';

-- Honor the typed aggregate contract through a fixed native reference relation.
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

-- Compare exposed results and require the intended aggregate placement.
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
SELECT data_proxy.assert_aggregate('count(*),count(id),sum(id),avg(id),min(id),max(id)','',true);
SELECT data_proxy.assert_aggregate('count(fdw_aggregates.*),count(*),count(id),sum(id)','',true);
SELECT data_proxy.assert_aggregate('flag,count(fdw_aggregates.*),sum(id)','GROUP BY flag ORDER BY flag NULLS LAST',true);
SELECT data_proxy.assert_aggregate('count(DISTINCT fdw_aggregates.*)','',false);
SELECT data_proxy.assert_aggregate('count(fdw_aggregates.*) FILTER(WHERE flag)','',false);
SELECT data_proxy.assert_aggregate('count(fdw_aggregates.*)','WHERE length(label)>0',false);
SELECT data_proxy.assert_aggregate('count(ROW(id,flag))','',false);
SELECT data_proxy.assert_aggregate('flag,count(*),count(id),sum(id),avg(id),min(id),max(id)','GROUP BY flag ORDER BY flag NULLS LAST',true);
-- Assert the encoded aggregate request. A grouped request lists keys then aggregates, and an ungrouped one sends an empty group list.
DO $$
DECLARE
  request jsonb;
BEGIN
  EXECUTE 'SELECT flag, count(*), sum(id) FROM public.fdw_aggregates GROUP BY flag';
  request := current_setting('test.aggregate_request')::jsonb;
  IF request IS DISTINCT FROM '{"operation":"aggregate","group_by":[{"column":"flag","type":"boolean"}],"aggregates":[{"function":"count"},{"function":"sum","column":"id","type":"bigint"}]}'::jsonb THEN
    RAISE EXCEPTION 'grouped aggregate request changed: %', request;
  END IF;
  EXECUTE 'SELECT count(*), avg(id), min(id), max(id), count(flag) FROM public.fdw_aggregates';
  request := current_setting('test.aggregate_request')::jsonb;
  IF request IS DISTINCT FROM '{"operation":"aggregate","group_by":[],"aggregates":[{"function":"count"},{"function":"avg","column":"id","type":"bigint"},{"function":"min","column":"id","type":"bigint"},{"function":"max","column":"id","type":"bigint"},{"function":"count","column":"flag","type":"boolean"}]}'::jsonb THEN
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
RESET enable_material;

-- A non-null composite can contain only NULL fields and must still count.
INSERT INTO public.aggregate_reference VALUES (NULL,NULL,NULL,NULL,NULL);
SELECT data_proxy.assert_aggregate('count(fdw_aggregates.*),count(*),count(id),count(flag)','',true);
SELECT data_proxy.assert_aggregate('count(fdw_aggregates.*),count(label)','',false);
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

-- Malformed carriers and cancellation must release upper-scan resources.
CREATE FUNCTION data_proxy.bad_aggregate(request jsonb) RETURNS TABLE(result text[])
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=pg_catalog AS $$
BEGIN
  CASE current_setting('test.aggregate_failure',true)
    WHEN 'null' THEN result:=NULL;
    WHEN 'width' THEN result:=ARRAY['1'];
    WHEN 'dimensions' THEN result:=ARRAY[['1','0']];
    WHEN 'invalid' THEN result:=ARRAY['not-an-integer','0'];
    WHEN 'slow' THEN PERFORM pg_sleep(10); result:=ARRAY['0','0'];
    WHEN 'planning-error' THEN RAISE EXCEPTION 'aggregate reader executed during planning';
  END CASE;
  RETURN NEXT;
END
$$;

-- Assert an upper-scan error without replacing its SQLSTATE.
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
SET test.aggregate_failure='null';
SELECT data_proxy.aggregate_error('SELECT count(*),sum(id) FROM public.fdw_aggregates','42804');
SET test.aggregate_failure='width';
SELECT data_proxy.aggregate_error('SELECT count(*),sum(id) FROM public.fdw_aggregates','42804');
SET test.aggregate_failure='dimensions';
SELECT data_proxy.aggregate_error('SELECT count(*),sum(id) FROM public.fdw_aggregates','42804');
SET test.aggregate_failure='invalid';
SELECT data_proxy.aggregate_error('SELECT count(*),sum(id) FROM public.fdw_aggregates','22P02');
SET test.aggregate_failure='slow';
SET statement_timeout='100ms';
\set VERBOSITY sqlstate
\set ON_ERROR_STOP off
SELECT count(*),sum(id) FROM public.fdw_aggregates;
\set ON_ERROR_STOP on
\set VERBOSITY default
RESET statement_timeout;
ALTER FOREIGN TABLE public.fdw_aggregates OPTIONS (SET aggregate_function 'data_proxy.aggregate_results');
SELECT data_proxy.assert_aggregate('count(*),sum(id)','',true);
DROP FUNCTION data_proxy.bad_aggregate(jsonb),data_proxy.aggregate_error(text,text);
ALTER FOREIGN TABLE public.fdw_aggregates OPTIONS (SET aggregation 'false');
SELECT data_proxy.assert_aggregate('count(*)','',false);
SELECT data_proxy.assert_aggregate('count(fdw_aggregates.*)','',false);
TRUNCATE public.aggregate_reference;
ALTER FOREIGN TABLE public.fdw_aggregates OPTIONS (SET aggregation 'true');
SELECT data_proxy.assert_aggregate('count(fdw_aggregates.*),count(*),count(id)','',true);
DO $$ BEGIN
  IF (SELECT count(t.*) FROM public.fdw_aggregates t)<>0 THEN RAISE EXCEPTION 'empty whole-row count is not zero'; END IF;
END $$;
DROP FUNCTION data_proxy.assert_aggregate(text,text,boolean);
DROP FOREIGN TABLE public.fdw_aggregates;
DROP FUNCTION data_proxy.aggregate_results(jsonb),data_proxy.aggregate_rows(jsonb);
DROP TABLE public.aggregate_reference;
DROP SERVER proxy_aggregates;
DROP EXTENSION pg_data_proxy;
\o
SELECT 'pg_data_proxy aggregate paths passed';
