\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
CREATE EXTENSION pg_data_proxy;
\getenv regression_input PG_ABS_SRCDIR
\ir :regression_input/fixtures/sdk.sql
CREATE SERVER upper_server FOREIGN DATA WRAPPER pg_data_proxy;
CREATE TABLE public.upper_reference(id bigint, label text);
INSERT INTO public.upper_reference VALUES(1,'a'),(2,'a'),(3,'b');
CREATE FUNCTION backends.upper_rows(request jsonb) RETURNS SETOF record
LANGUAGE plpgsql STABLE SET search_path=pg_catalog AS $$
BEGIN
  PERFORM data_proxy.sdk_capture('upper_request',request);
  IF request ? 'aggregate' THEN
    IF jsonb_array_length(request #> '{aggregate,group_by}')=0 THEN
      RETURN QUERY SELECT count(*),sum(id),avg(id) FROM public.upper_reference;
    ELSE RETURN QUERY SELECT label,count(*) FROM public.upper_reference GROUP BY label;
    END IF;
  ELSE RETURN QUERY SELECT * FROM public.upper_reference;
  END IF;
END $$;
CREATE FOREIGN TABLE public.upper_rows(id bigint,label text COLLATE "C") SERVER upper_server OPTIONS(backends 'upper_rows');
SELECT data_proxy.sdk_bind('public.upper_rows','backends.upper_rows(jsonb)');
UPDATE data_proxy.backends SET capabilities='{"aggregates":["count","sum","avg","min","max"]}';
DO $$ DECLARE actual jsonb; BEGIN
  SELECT to_jsonb(r) INTO actual FROM (SELECT count(*),sum(id),avg(id) FROM public.upper_rows) r;
  IF actual IS DISTINCT FROM (SELECT to_jsonb(r) FROM (SELECT count(*),sum(id),avg(id) FROM public.upper_reference) r) THEN
    RAISE EXCEPTION 'pushed aggregate values differ: %',actual;
  END IF;
  IF NOT (SELECT request ? 'aggregate' FROM data_proxy.sdk_requests WHERE tag='upper_request') THEN
    RAISE EXCEPTION 'declared aggregate stayed local';
  END IF;
END $$;
\echo ok - a single declared backend receives exact aggregates
DO $$ DECLARE actual jsonb; expected jsonb; BEGIN
  SELECT jsonb_agg(to_jsonb(r) ORDER BY label) INTO actual FROM (SELECT label,count(*) FROM public.upper_rows GROUP BY label) r;
  SELECT jsonb_agg(to_jsonb(r) ORDER BY label) INTO expected FROM (SELECT label,count(*) FROM public.upper_reference GROUP BY label) r;
  IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION 'pushed groups differ: % / %',actual,expected; END IF;
  IF jsonb_array_length((SELECT request #> '{aggregate,group_by}' FROM data_proxy.sdk_requests WHERE tag='upper_request')) IS DISTINCT FROM 1 THEN
    RAISE EXCEPTION 'grouping key stayed local';
  END IF;
  PERFORM count(*) FROM public.upper_rows WHERE length(label)>0;
  IF (SELECT request ? 'aggregate' FROM data_proxy.sdk_requests WHERE tag='upper_request') THEN
    RAISE EXCEPTION 'a local qualification permitted an aggregate push';
  END IF;
END $$;
\echo ok - grouping pushes and a local qualification forbids aggregate pushdown
UPDATE data_proxy.backends SET capabilities = capabilities || '{"order":{"text":["C"]},"limit":true}';
DO $$ BEGIN
  PERFORM label,count(*) FROM public.upper_rows GROUP BY label ORDER BY label LIMIT 1;
  IF (SELECT request ->> 'limit' FROM data_proxy.sdk_requests WHERE tag='upper_request') IS DISTINCT FROM '1' THEN
    RAISE EXCEPTION 'grouped top-N did not push';
  END IF;
END $$;
\echo ok - ordering and limits over groups reach the backend without pathkeys
SET request.jwt.claims='{"sub":"denied"}';
DO $$ BEGIN
  IF (SELECT count(*) FROM public.upper_rows) <> 0
    OR (SELECT sum(id) FROM public.upper_rows) IS NOT NULL
    OR EXISTS(SELECT label,count(*) FROM public.upper_rows GROUP BY label) THEN
    RAISE EXCEPTION 'empty authorization changed aggregate semantics';
  END IF;
END $$;
\echo ok - an empty policy preserves the ungrouped zero row and empty groups
DROP FOREIGN TABLE public.upper_rows;
DROP FUNCTION backends.upper_rows(jsonb);
DROP TABLE public.upper_reference;
DROP SERVER upper_server;
DROP EXTENSION pg_data_proxy;
\o
SELECT 'pg_data_proxy upper paths passed';
