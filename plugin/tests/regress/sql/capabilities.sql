\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
CREATE EXTENSION pg_data_proxy;
\getenv regression_input PG_ABS_SRCDIR
\ir :regression_input/fixtures/sdk.sql
CREATE SERVER capability_server FOREIGN DATA WRAPPER pg_data_proxy;
CREATE TABLE public.capability_reference(id bigint, name text COLLATE "C", active boolean);
INSERT INTO public.capability_reference VALUES (1,'one',true),(2,'two',false),(3,NULL,NULL);
CREATE FUNCTION backends.capability_rows(request jsonb) RETURNS SETOF record
LANGUAGE plpgsql STABLE SET search_path = pg_catalog AS $$
BEGIN
  PERFORM data_proxy.sdk_capture('capability_request', request);
  RETURN QUERY SELECT * FROM public.capability_reference;
END $$;
CREATE FOREIGN TABLE public.capability_rows(id bigint, name text COLLATE "C", active boolean)
SERVER capability_server OPTIONS(backends 'capability_rows', unique_key 'id');
SELECT data_proxy.sdk_bind('public.capability_rows','backends.capability_rows(jsonb)');
SELECT * FROM public.capability_rows WHERE id = 2;
DO $$ BEGIN
  IF data_proxy.sdk_plain_request('capability_request') ? 'predicates' THEN
    RAISE EXCEPTION 'empty capabilities received work';
  END IF;
END $$;
UPDATE data_proxy.backends SET capabilities = '{"predicates":{"bigint":["eq","gt","eq_any"],"text":["like"],"boolean":["is_true"]}}';
DO $$ DECLARE ids bigint[]; request jsonb; BEGIN
  SELECT array_agg(id) INTO ids FROM public.capability_rows WHERE id = 2;
  SELECT r.request INTO request FROM data_proxy.sdk_requests r WHERE tag='capability_request';
  IF ids <> ARRAY[2::bigint] THEN RAISE EXCEPTION 'PostgreSQL lost predicate recheck'; END IF;
  IF request #>> '{predicates,exact,0,op}' IS DISTINCT FROM 'eq'
    OR request #>> '{predicates,exact,0,value}' IS DISTINCT FROM '2' THEN
    RAISE EXCEPTION 'declared equality did not reach backend: %', request;
  END IF;
END $$;
\echo ok - capabilities control exact predicates and PostgreSQL retains rechecks
SET plan_cache_mode=force_generic_plan;
PREPARE capability_plan(bigint) AS SELECT id FROM public.capability_rows WHERE id > $1;
EXECUTE capability_plan(1);
DO $$ BEGIN
  IF (SELECT request #>> '{predicates,exact,0,value}' FROM data_proxy.sdk_requests WHERE tag='capability_request') IS DISTINCT FROM '1' THEN
    RAISE EXCEPTION 'first parameter did not bind';
  END IF;
END $$;
EXECUTE capability_plan(2);
DO $$ BEGIN
  IF (SELECT request #>> '{predicates,exact,0,value}' FROM data_proxy.sdk_requests WHERE tag='capability_request') IS DISTINCT FROM '2' THEN
    RAISE EXCEPTION 'generic parameter retained previous value';
  END IF;
END $$;
DEALLOCATE capability_plan;
RESET plan_cache_mode;
\echo ok - a generic plan binds current parameter values on every scan
UPDATE data_proxy.backends SET capabilities = '{"predicates":{"bigint":["eq","neq","lt","lte","gt","gte","eq_any","neq_all","distinct","is_null","is_not_null"],"text":["like","ilike"],"boolean":["is_true","is_false","is_unknown"]},"order":{"bigint":["C"]},"limit":true}';
DO $$ DECLARE item record; request jsonb; BEGIN
  FOR item IN SELECT * FROM (VALUES
    ('id < 2','lt'), ('id <= 2','lte'), ('id >= 2','gte'), ('id <> 2','neq'),
    ('id = ANY(ARRAY[1,3]::bigint[])','eq_any'), ('id <> ALL(ARRAY[1,NULL]::bigint[])','neq_all'),
    ('id IS DISTINCT FROM 2','distinct'), ('id IS NULL','is_null'), ('id IS NOT NULL','is_not_null'),
    ('active IS TRUE','is_true'), ('active IS FALSE','is_false'), ('active IS UNKNOWN','is_unknown'),
    ('name LIKE ''o%''','like'), ('name ILIKE ''O%''','ilike')
  ) cases(clause, operation) LOOP
    EXECUTE 'SELECT * FROM public.capability_rows WHERE ' || item.clause;
    SELECT r.request INTO request FROM data_proxy.sdk_requests r WHERE tag='capability_request';
    IF request #>> '{predicates,exact,0,op}' IS DISTINCT FROM item.operation THEN
      RAISE EXCEPTION 'predicate % did not push: %', item.clause, request;
    END IF;
  END LOOP;
END $$;
\echo ok - the exact operator alphabet reaches declared backends
DO $$ DECLARE request jsonb; plan jsonb; BEGIN
  PERFORM id FROM public.capability_rows ORDER BY id LIMIT 1 OFFSET 1;
  SELECT r.request INTO request FROM data_proxy.sdk_requests r WHERE tag='capability_request';
  IF request ->> 'limit' IS DISTINCT FROM '2' OR request #>> '{order,0,column}' IS DISTINCT FROM 'id' THEN
    RAISE EXCEPTION 'top-N request did not contain the fetch count and complete order: %', request;
  END IF;
  EXECUTE 'EXPLAIN (FORMAT JSON) SELECT * FROM public.capability_rows ORDER BY id LIMIT 1' INTO plan;
  IF NOT jsonb_path_exists(plan, '$.** ? (@."Node Type" == "Sort")') THEN
    RAISE EXCEPTION 'backend incorrectly claimed pathkeys';
  END IF;
  PERFORM id FROM public.capability_rows WHERE length(name)>1 ORDER BY id LIMIT 1;
  IF (SELECT r.request ? 'limit' FROM data_proxy.sdk_requests r WHERE tag='capability_request') THEN
    RAISE EXCEPTION 'a local qualification permitted an unsafe backend cut';
  END IF;
END $$;
\echo ok - top-N keeps a PostgreSQL sort and local qualifications forbid a backend cut
DO $$ DECLARE request jsonb; BEGIN
  PERFORM id FROM public.capability_rows WHERE id=1 OR id>2;
  SELECT r.request INTO request FROM data_proxy.sdk_requests r WHERE tag='capability_request';
  IF request #>> '{predicates,exact,0,op}' IS DISTINCT FROM 'or' THEN
    RAISE EXCEPTION 'an exact OR tree stayed local: %',request;
  END IF;
  PERFORM id FROM public.capability_rows WHERE id=1 OR length(name)>0;
  IF (SELECT r.request ? 'predicates' FROM data_proxy.sdk_requests r WHERE tag='capability_request') THEN
    RAISE EXCEPTION 'a partial OR tree reached the backend';
  END IF;
END $$;
\echo ok - exact trees push as a whole and a local branch keeps the whole OR local
DO $$ DECLARE plan jsonb; BEGIN
  EXECUTE 'EXPLAIN (ANALYZE, FORMAT JSON) SELECT id FROM public.capability_rows WHERE id = 2' INTO plan;
  IF NOT jsonb_path_exists(plan, '$.** ? (@."pg_data_proxy backend capability_rows rows" == 3)') THEN
    RAISE EXCEPTION 'ANALYZE did not report actual backend rows: %', plan;
  END IF;
  IF jsonb_path_exists(plan, '$.**."pg_data_proxy backend capability_rows request"') THEN
    RAISE EXCEPTION 'default EXPLAIN exposed a request';
  END IF;
END $$;
SET pg_data_proxy.explain_requests = on;
DO $$ DECLARE plan jsonb; BEGIN
  EXECUTE 'EXPLAIN (ANALYZE, FORMAT JSON) SELECT id FROM public.capability_rows' INTO plan;
  IF NOT jsonb_path_exists(plan, '$.**."pg_data_proxy backend capability_rows request"') THEN
    RAISE EXCEPTION 'superuser diagnostic did not expose the request';
  END IF;
END $$;
RESET pg_data_proxy.explain_requests;
\echo ok - ANALYZE reports backend rows and request text requires the superuser setting
CREATE FUNCTION backends.numeric_rows(request jsonb) RETURNS SETOF record LANGUAGE plpgsql STABLE AS $$
BEGIN
  PERFORM data_proxy.sdk_capture('numeric_request',request);
  RETURN QUERY SELECT v FROM (VALUES (1.25::numeric),(2.50::numeric)) t(v);
END $$;
CREATE FOREIGN TABLE public.numeric_rows(v numeric OPTIONS(source_type 'BUDGET(18,2)'))
SERVER capability_server OPTIONS(backends 'numeric_rows');
SELECT data_proxy.sdk_bind('public.numeric_rows','backends.numeric_rows(jsonb)');
UPDATE data_proxy.backends SET capabilities='{"predicates":{"numeric":["gt"]},"source_types":{"numeric":["BUDGET({p},{s})"]}}' WHERE name='numeric_rows';
DO $$ BEGIN
  PERFORM v FROM public.numeric_rows WHERE v > 1.3;
  IF (SELECT request #>> '{predicates,exact,0,type}' FROM data_proxy.sdk_requests WHERE tag='numeric_request') IS DISTINCT FROM 'numeric' THEN
    RAISE EXCEPTION 'the published decimal precision did not prove exact numeric pushdown';
  END IF;
END $$;
\echo ok - source precision proves exact pushdown for an unconstrained PostgreSQL numeric
DO $$ DECLARE source text; plan jsonb; BEGIN
  FOREACH source IN ARRAY ARRAY['BUDGET(19,2)','BUDGET(18,19)','BUDGET(x,2)'] LOOP
    EXECUTE format('ALTER FOREIGN TABLE public.numeric_rows ALTER COLUMN v OPTIONS (SET source_type %L)',source);
    EXECUTE 'EXPLAIN (FORMAT JSON) SELECT v FROM public.numeric_rows WHERE v>1.3' INTO plan;
    IF jsonb_path_exists(plan,'$.** ? (@."pg_data_proxy predicate candidates" > 0)') THEN
      RAISE EXCEPTION 'invalid source template pushed: %',source;
    END IF;
  END LOOP;
END $$;
ALTER FOREIGN TABLE public.numeric_rows ALTER COLUMN v OPTIONS (SET source_type 'BUDGET(18,2)');
INSERT INTO data_proxy.backends(name,handler,capabilities) VALUES
('numeric_other','backends.numeric_rows(jsonb)','{"predicates":{"numeric":["gt"]}}');
ALTER FOREIGN TABLE public.numeric_rows OPTIONS (SET backends 'numeric_rows,numeric_other');
DO $$ DECLARE plan jsonb; BEGIN
  EXECUTE 'EXPLAIN (FORMAT JSON) SELECT v FROM public.numeric_rows WHERE v>1.3' INTO plan;
  IF jsonb_path_exists(plan,'$.** ? (@."pg_data_proxy predicate candidates" > 0)') THEN
    RAISE EXCEPTION 'the second backend did not declare the source representation';
  END IF;
END $$;
UPDATE data_proxy.backends SET capabilities=capabilities||'{"source_types":{"numeric":["BUDGET({p},{s})"]}}' WHERE name='numeric_other';
DO $$ DECLARE plan jsonb; BEGIN
  EXECUTE 'EXPLAIN (FORMAT JSON) SELECT v FROM public.numeric_rows WHERE v>1.3' INTO plan;
  IF NOT jsonb_path_exists(plan,'$.** ? (@."pg_data_proxy predicate candidates" == 1)') THEN
    RAISE EXCEPTION 'matching source declarations did not intersect';
  END IF;
END $$;
\echo ok - source templates reject invalid precision and every backend must declare the representation
DROP FOREIGN TABLE public.numeric_rows;
DROP FUNCTION backends.numeric_rows(jsonb);
DROP FOREIGN TABLE public.capability_rows;
DROP FUNCTION backends.capability_rows(jsonb);
DROP TABLE public.capability_reference;
DROP SERVER capability_server;
DROP EXTENSION pg_data_proxy;
\o
SELECT 'pg_data_proxy capability planning passed';
