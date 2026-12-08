-- Local SQL fixtures isolate the FDW/PostgREST boundary from application services.
CREATE EXTENSION pg_data_proxy;
CREATE ROLE plugin_http NOLOGIN;
CREATE SCHEMA api;
CREATE TABLE api.reference (
  id bigint, flag boolean, name text, amount numeric, payload jsonb, stamp timestamp
);
INSERT INTO api.reference VALUES
  (1,true,'alpha',1.25,'{"text":"á","items":[1,null]}','2026-01-02 03:04:05'),
  (2,false,'beta',NULL,NULL,NULL),
  (3,NULL,'charlie',-3.75,'[1,2]','2026-01-03 03:04:05'),
  (4,true,'delta',2.50,NULL,NULL),
  (NULL,true,'null-id',NULL,NULL,NULL),
  ('-9223372036854775808',false,'minimum',0,NULL,NULL),
  ('9223372036854775807',NULL,'maximum',0,NULL,NULL);
INSERT INTO api.reference
SELECT 10000+n,n%2=0,'group-'||n,0,NULL,NULL FROM generate_series(1,2100) t(n);
-- PostgreSQL rechecks predicates, so this reader deliberately returns every row.
CREATE FUNCTION data_proxy.http_read(jsonb)
RETURNS TABLE(id bigint,flag boolean,name text,amount numeric,payload text,stamp timestamp)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog AS $$
  SELECT id,flag,name,amount,payload::text,stamp FROM api.reference
$$;
REVOKE ALL ON FUNCTION data_proxy.http_read(jsonb) FROM public;
GRANT USAGE ON SCHEMA api,data_proxy TO plugin_http;
GRANT EXECUTE ON FUNCTION data_proxy.http_read(jsonb) TO plugin_http;
CREATE SERVER plugin_http FOREIGN DATA WRAPPER pg_data_proxy;
CREATE FOREIGN TABLE api.rows (
  id bigint,flag boolean,name text,amount numeric,payload jsonb,stamp timestamp
) SERVER plugin_http OPTIONS (read_function 'data_proxy.http_read',rows '1000');
GRANT SELECT ON api.rows,api.reference TO plugin_http;

-- Exercise PostgreSQL input conversion without source connectors or JWT setup.
CREATE TABLE api.typed_reference (
  id bigint PRIMARY KEY,n numeric(38,9),d double precision,day date,
  ts timestamp(6),tz timestamptz(6),t text,j jsonb,nested jsonb
);
INSERT INTO api.typed_reference VALUES
  (1,9007199254740993.000000001,0.1,'2024-02-29','2024-02-29 12:34:56.123456',
   '2024-02-29 12:49:56.123456+05:45','São Paulo','{"k":"value"}','{"x":{"y":"nested","items":[1,null]}}'),
  (2,-9007199254740993.000000001,-1.25,'1970-01-01','1970-01-01 00:00:00',
   '1970-01-01 00:00:00-03','quote'' comma, slash\','null','[1,{"x":null}]'),
  (3,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL),
  (4,0,1e100,'2025-01-01','2025-01-01 00:00:00.000001',
   '2025-01-01 00:00:00.000001+00','','{"k":"other"}','[]');
CREATE FUNCTION data_proxy.http_typed_read(jsonb)
RETURNS TABLE(id bigint,n numeric,d double precision,day date,ts timestamp,tz timestamptz,t text,j text,nested text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog AS $$
  SELECT id,n,d,day,ts,tz,t,j::text,nested::text FROM api.typed_reference
$$;
REVOKE ALL ON FUNCTION data_proxy.http_typed_read(jsonb) FROM public;
GRANT EXECUTE ON FUNCTION data_proxy.http_typed_read(jsonb) TO plugin_http;
CREATE FOREIGN TABLE api.typed (
  id bigint,n numeric(38,9),d double precision,day date,
  ts timestamp(6),tz timestamptz(6),t text,j jsonb,nested jsonb
) SERVER plugin_http OPTIONS (read_function 'data_proxy.http_typed_read');
GRANT SELECT ON api.typed,api.typed_reference TO plugin_http;

-- Native SQL readers isolate whole-row aggregate planning from application services.
CREATE TABLE api.count_reference(id bigint,flag boolean,label text);
INSERT INTO api.count_reference VALUES (1,true,'one'),(NULL,false,'null-id'),(NULL,NULL,NULL);
CREATE FUNCTION data_proxy.http_count_read(jsonb) RETURNS SETOF api.count_reference
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog AS $$ SELECT * FROM api.count_reference $$;
CREATE FUNCTION data_proxy.http_count_aggregate(request jsonb) RETURNS TABLE(result text[])
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path=pg_catalog AS $$
DECLARE item jsonb; fields text[]:=ARRAY[]::text[]; groups text[]:=ARRAY[]::text[];
  column_name text; function_name text;
BEGIN
  IF request->>'operation' IS DISTINCT FROM 'aggregate'
    OR jsonb_array_length(coalesce(request->'predicates','[]'::jsonb))<>0 THEN
    RAISE EXCEPTION 'HTTP count fixture requires an unfiltered aggregate';
  END IF;
  FOR item IN SELECT jsonb_array_elements(request->'group_by') LOOP
    column_name:=item->>'column';
    IF column_name IS NULL OR column_name NOT IN ('id','flag') THEN RAISE EXCEPTION 'unsupported fixture group'; END IF;
    fields:=array_append(fields,format('%I::text',column_name));
    groups:=array_append(groups,format('%I',column_name));
  END LOOP;
  FOR item IN SELECT jsonb_array_elements(request->'aggregates') LOOP
    column_name:=item->>'column';
    function_name:=item->>'function';
    IF function_name IS NULL OR function_name NOT IN ('count','sum','avg','min','max')
      OR (column_name IS NULL AND function_name<>'count')
      OR (column_name IS NOT NULL AND column_name NOT IN ('id','flag'))
      OR (column_name='flag' AND function_name<>'count') THEN
      RAISE EXCEPTION 'unsupported fixture aggregate';
    END IF;
    fields:=array_append(fields,format('%s(%s)::text',function_name,CASE WHEN column_name IS NULL THEN '*' ELSE format('%I',column_name) END));
  END LOOP;
  RETURN QUERY EXECUTE 'SELECT ARRAY[' || array_to_string(fields,',') || '] FROM api.count_reference' ||
    CASE WHEN cardinality(groups)=0 THEN '' ELSE ' GROUP BY ' || array_to_string(groups,',') END;
END
$$;
REVOKE ALL ON FUNCTION data_proxy.http_count_read(jsonb),data_proxy.http_count_aggregate(jsonb) FROM public;
GRANT EXECUTE ON FUNCTION data_proxy.http_count_read(jsonb),data_proxy.http_count_aggregate(jsonb) TO plugin_http;
CREATE FOREIGN TABLE api.count_rows(id bigint,flag boolean,label text)
SERVER plugin_http OPTIONS(read_function 'data_proxy.http_count_read',aggregate_function 'data_proxy.http_count_aggregate',aggregation 'true');
GRANT SELECT ON api.count_rows,api.count_reference TO plugin_http;
