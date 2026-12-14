\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
SET client_min_messages = warning;
CREATE EXTENSION pg_data_proxy;
\getenv regression_input PG_ABS_SRCDIR
\ir :regression_input/fixtures/sdk.sql
CREATE SERVER proxy_escapes FOREIGN DATA WRAPPER pg_data_proxy;
CREATE TABLE public.escape_names(position int PRIMARY KEY, name text NOT NULL);
INSERT INTO public.escape_names VALUES
  (1, 'od"d' || chr(92) || 'n'), (2, 'tab' || chr(9) || 'name'),
  (3, 'new' || chr(10) || 'line'), (4, 'ctl' || chr(1) || 'byte'),
  (5, 'h' || chr(233) || 'llo ' || chr(128512));
DO $$ DECLARE columns text; BEGIN
  SELECT string_agg(format('%I bigint', name), ', ' ORDER BY position) INTO columns FROM public.escape_names;
  EXECUTE format('CREATE TABLE public.escape_reference(%s)', columns);
  EXECUTE 'INSERT INTO public.escape_reference VALUES (1,2,3,4,5),(-9223372036854775808,-2,-3,-4,-5),(9223372036854775807,20,30,40,50),(NULL,NULL,NULL,NULL,NULL)';
  EXECUTE format('CREATE FOREIGN TABLE public.escape_rows(%s) SERVER proxy_escapes OPTIONS (backends ''escape_rows'')', columns);
END $$;
CREATE FUNCTION backends.escape_rows(request jsonb) RETURNS SETOF record
LANGUAGE plpgsql STABLE SET search_path = pg_catalog AS $$
BEGIN
  PERFORM data_proxy.sdk_capture('test.escape_request', request);
  RETURN QUERY SELECT * FROM public.escape_reference;
END $$;
DO $$ BEGIN PERFORM data_proxy.sdk_bind('public.escape_rows', 'backends.escape_rows(jsonb)'); END $$;

CREATE FUNCTION public.escape_check(query text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE actual jsonb; expected jsonb; request jsonb;
BEGIN
  PERFORM data_proxy.sdk_capture('test.escape_request', NULL);
  EXECUTE 'SELECT coalesce(jsonb_agg(to_jsonb(r)), ''[]'') FROM (' || format(query, 'public.escape_rows') || ') r' INTO actual;
  EXECUTE 'SELECT coalesce(jsonb_agg(to_jsonb(r)), ''[]'') FROM (' || format(query, 'public.escape_reference') || ') r' INTO expected;
  IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION 'escaped query differs: % / %', actual, expected; END IF;
  request := data_proxy.sdk_plain_request('test.escape_request');
  IF request IS NOT NULL AND jsonb_path_query_array(request, '$.columns[*].name') IS DISTINCT FROM
    (SELECT jsonb_agg(name ORDER BY position) FROM public.escape_names) THEN
    RAISE EXCEPTION 'backend column names differ from catalog bytes: %', request;
  END IF;
END $$;
DO $$ DECLARE item record; BEGIN
  FOR item IN SELECT * FROM public.escape_names ORDER BY position LOOP
    PERFORM public.escape_check(format('SELECT * FROM %%s WHERE %I = %s', item.name, item.position));
  END LOOP;
END $$;
\echo ok - equality preserves all 5 escaped column names and their values
DO $$ DECLARE name text := (SELECT name FROM public.escape_names WHERE position = 1); BEGIN
  PERFORM public.escape_check(format('SELECT * FROM %%s WHERE %I = ANY(ARRAY[-9223372036854775808,NULL,9223372036854775807]::bigint[]) ORDER BY %I', name, name));
  PERFORM public.escape_check(format('SELECT * FROM %%s WHERE %I <> ALL(ARRAY[]::bigint[]) ORDER BY %I', name, name));
END $$;
\echo ok - escaped array predicates preserve NULL, both int64 bounds and empty arrays
DO $$ DECLARE item record; BEGIN
  FOR item IN SELECT * FROM public.escape_names ORDER BY position LOOP
    PERFORM public.escape_check(format('SELECT * FROM %%s ORDER BY %I DESC NULLS FIRST', item.name));
  END LOOP;
END $$;
\echo ok - PostgreSQL orders all 5 escaped names without backend ordering work
DO $$ DECLARE group_name text; value_name text; BEGIN
  SELECT name INTO group_name FROM public.escape_names WHERE position = 2;
  SELECT name INTO value_name FROM public.escape_names WHERE position = 4;
  PERFORM public.escape_check(format('SELECT %1$I, count(*), sum(%2$I) FROM %%s GROUP BY %1$I ORDER BY %1$I', group_name, value_name));
  PERFORM public.escape_check(format('SELECT count(*) FROM %%s WHERE %I > 0', (SELECT name FROM public.escape_names WHERE position = 1)));
END $$;
\echo ok - escaped grouping keys, sum inputs and aggregate predicates keep native results
DROP FOREIGN TABLE public.escape_rows;
DROP FUNCTION backends.escape_rows(jsonb), public.escape_check(text);
DROP TABLE public.escape_reference, public.escape_names;
DROP SERVER proxy_escapes;
DROP EXTENSION pg_data_proxy;
SELECT 'pg_data_proxy escapes passed';
