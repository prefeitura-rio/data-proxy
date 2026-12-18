-- Native twins for PostgreSQL executor and value-conversion checks.
CREATE EXTENSION pg_data_proxy;
\getenv shared_fixtures PLUGIN_SHARED_FIXTURES
\ir :shared_fixtures/sdk.sql
CREATE SCHEMA cases;
CREATE TYPE cases.mood AS ENUM ('quiet', 'busy');
CREATE DOMAIN cases.positive AS integer CHECK (VALUE > 0);
CREATE TABLE cases.reference (
  id bigint, k boolean, value numeric, label text, span int8range,
  address inet, network cidr, mood cases.mood, positive cases.positive,
  duration interval, items integer[]
);
INSERT INTO cases.reference VALUES
  (1,true,1.25,'á','[1,4)','192.0.2.1','192.0.2.0/24','quiet',1,'1 day',ARRAY[1,NULL,3]),
  (2,false,-2.5,'two','(4,9]','2001:db8::1','2001:db8::/32','busy',2,'-2 hours',ARRAY[]::integer[]),
  (3,true,0,'','empty','127.0.0.1','127.0.0.0/8','quiet',3,'0',ARRAY[[1,2],[3,4]]),
  (4,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL),
  (5,false,9999999999999999.99,repeat('界',3000),'(,)','::1','::1/128','busy',4,'1 mon 2 days',ARRAY[0,-1]),
  (NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL,NULL);
CREATE SERVER cases FOREIGN DATA WRAPPER pg_data_proxy;
CREATE FUNCTION backends.cases(jsonb) RETURNS SETOF record LANGUAGE sql STABLE
SET search_path = pg_catalog AS 'SELECT * FROM cases.reference';
CREATE FOREIGN TABLE cases.rows (
  id bigint, k boolean, value numeric, label text, span int8range,
  address inet, network cidr, mood cases.mood, positive cases.positive,
  duration interval, items integer[]
) SERVER cases OPTIONS (backends 'cases');
SELECT data_proxy.sdk_bind('cases.rows', 'backends.cases(jsonb)');
CREATE FUNCTION cases.same(name text, query text) RETURNS void LANGUAGE plpgsql AS $$
DECLARE actual jsonb; expected jsonb;
BEGIN
  IF position(':rows' IN query) = 0 THEN RAISE EXCEPTION 'missing relation placeholder: %', name; END IF;
  EXECUTE 'SELECT coalesce(jsonb_agg(to_jsonb(r) ORDER BY to_jsonb(r)::text), ''[]'') FROM (' ||
    replace(query, ':rows', 'cases.rows') || ') r' INTO actual;
  EXECUTE 'SELECT coalesce(jsonb_agg(to_jsonb(r) ORDER BY to_jsonb(r)::text), ''[]'') FROM (' ||
    replace(query, ':rows', 'cases.reference') || ') r' INTO expected;
  IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION '% differs: % / %', name, actual, expected; END IF;
END $$;
CREATE FUNCTION cases.error(query text, expected text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  BEGIN EXECUTE query;
  EXCEPTION WHEN OTHERS THEN
    IF SQLSTATE = expected THEN RETURN; END IF;
    RAISE EXCEPTION 'expected %, got %: %', expected, SQLSTATE, SQLERRM;
  END;
  RAISE EXCEPTION 'expected %, command succeeded: %', expected, query;
END $$;
