\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages=warning;
BEGIN;
CREATE FUNCTION pg_temp.connection_query(jsonb) RETURNS text
AS '$libdir/pg_data_proxy_duckdb', 'pg_data_proxy_compose_backend_query' LANGUAGE C STABLE STRICT;
DO $$ BEGIN
  IF EXISTS (SELECT FROM backends.duckdb__sources WHERE name='bigquery') THEN
    RAISE EXCEPTION 'an implicit BigQuery connection exists';
  END IF;
END $$;
SELECT backends.duckdb__provision_connections('{"My-BQ.Connection":{"type":"bigquery","settings":{}}}');
SELECT backends.duckdb__provision_connections('{"bq-prod":{"type":"bigquery","settings":{}}}');
DO $$ BEGIN
  IF NOT EXISTS (SELECT FROM backends.duckdb__sources WHERE name='bq-prod') THEN
    RAISE EXCEPTION 'a deployment connection name with a hyphen is missing';
  END IF;
END $$;
SELECT backends.duckdb__provision_connections('{
  "first":{"type":"bigquery","settings":{},"credentialsDirectory":"/sources/first"},
  "second":{"type":"bigquery","settings":{},"credentialsDirectory":"/sources/second"},
  "identity":{"type":"bigquery","settings":{},"credentialsDirectory":null}
}');
DO $$ DECLARE first_load text; second_load text; BEGIN
  SELECT load INTO STRICT first_load FROM backends.duckdb__sources WHERE name='first' AND type='bigquery' AND scan_function='bigquery_scan';
  SELECT load INTO STRICT second_load FROM backends.duckdb__sources WHERE name='second' AND type='bigquery' AND scan_function='bigquery_scan';
  IF first_load=second_load OR position('/sources/first/key.json' IN first_load)=0
    OR position('/sources/second/key.json' IN second_load)=0
    OR position('SERVICE_ACCOUNT_PATH' IN first_load)=0
    OR position('GOOGLE_APPLICATION_CREDENTIALS' IN first_load)>0 THEN
    RAISE EXCEPTION 'named credentials share an identity or use global authentication';
  END IF;
  IF (SELECT load FROM backends.duckdb__sources WHERE name='identity') LIKE '%SERVICE_ACCOUNT_PATH%' THEN
    RAISE EXCEPTION 'workload identity requires a key';
  END IF;
END $$;
\echo ok - named BigQuery connections retain separate credentials and support workload identity
DO $$ DECLARE request jsonb; first_query text; second_query text; item text; BEGIN
  request := '{"version":1,"table":{"schema":"default__plugin","name":"rows","source":"project.dataset.rows"},
    "columns":[{"name":"id","type":"BIGINT"}],"policy":{"all":true},
    "sources":[{"name":"first","reference":"project.dataset.rows","include":[{"type":"all"}],"exclude":[]}]}'::jsonb;
  first_query := pg_temp.connection_query(request);
  second_query := pg_temp.connection_query(jsonb_set(request,'{sources,0,name}','"second"'));
  IF first_query=second_query OR position('project.dataset.rows' IN first_query)=0
    OR position('bigquery_scan' IN first_query)=0 THEN
    RAISE EXCEPTION 'same-project connections share a scan identity or change the adapter reference';
  END IF;
  IF first_query=pg_temp.connection_query(jsonb_set(request,'{sources,0,reference}','"other.dataset.rows"')) THEN
    RAISE EXCEPTION 'one connection shares a catalog across projects';
  END IF;
  PERFORM backends.duckdb__provision_connections('{"first":{"type":"bigquery","settings":{}},"second":{"type":"bigquery","settings":{}}}');
  IF first_query=pg_temp.connection_query(request) THEN
    RAISE EXCEPTION 'credential changes retain the old attached identity';
  END IF;
  FOREACH item IN ARRAY ARRAY['missing','bigquery'] LOOP
    BEGIN
      PERFORM pg_temp.connection_query(jsonb_set(request,'{sources,0,name}',to_jsonb(item)));
      RAISE EXCEPTION 'unknown connection succeeded';
    EXCEPTION WHEN invalid_parameter_value THEN
      IF position(item IN SQLERRM)=0 THEN RAISE EXCEPTION 'unknown connection error omits its name'; END IF;
    END;
  END LOOP;
  FOREACH item IN ARRAY ARRAY['project.dataset','project.dataset.rows.extra','project dataset.rows','project=other.dataset.rows'] LOOP
    BEGIN
      PERFORM pg_temp.connection_query(jsonb_set(request,'{sources,0,reference}',to_jsonb(item)));
      RAISE EXCEPTION 'invalid BigQuery reference succeeded';
    EXCEPTION WHEN invalid_parameter_value THEN NULL;
    END;
  END LOOP;
END $$;
\echo ok - scans isolate same-project connections and reject unknown names and invalid references
DO $$ DECLARE item record; before_rows jsonb; BEGIN
  SELECT jsonb_agg(to_jsonb(s) ORDER BY name) INTO before_rows FROM backends.duckdb__sources s;
  FOR item IN SELECT * FROM (VALUES
    ('null map','null'::jsonb),('array map','[]'::jsonb),('missing type','{"broken":{}}'::jsonb),
    ('unknown adapter','{"broken":{"type":"postgres","settings":{}}}'::jsonb),
    ('reserved connection','{"ducklake":{"type":"bigquery","settings":{}}}'::jsonb),
    ('empty name','{"":{"type":"bigquery","settings":{}}}'::jsonb),
    ('scalar entry','{"broken":1}'::jsonb),
    ('unknown setting','{"broken":{"type":"bigquery","settings":{"unknown":true}}}'::jsonb),
    ('scalar settings','{"broken":{"type":"bigquery","settings":[]}}'::jsonb),
    ('relative directory','{"broken":{"type":"bigquery","settings":{},"credentialsDirectory":"relative"}}'::jsonb),
    ('empty directory','{"broken":{"type":"bigquery","settings":{},"credentialsDirectory":""}}'::jsonb),
    ('unknown key','{"broken":{"type":"bigquery","settings":{},"credentials":{}}}'::jsonb)
  ) cases(name,document) LOOP
    BEGIN
      PERFORM backends.duckdb__provision_connections(item.document);
      RAISE EXCEPTION 'invalid connection document succeeded: %',item.name;
    EXCEPTION WHEN invalid_parameter_value THEN NULL;
    END;
    IF (SELECT jsonb_agg(to_jsonb(s) ORDER BY name) FROM backends.duckdb__sources s) IS DISTINCT FROM before_rows THEN
      RAISE EXCEPTION 'invalid provisioning changed connections: %',item.name;
    END IF;
  END LOOP;
  BEGIN
    PERFORM backends.duckdb__provision_connections(NULL);
    RAISE EXCEPTION 'SQL NULL connection map succeeded';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;
END $$;
\echo ok - invalid connection maps fail atomically without an adapter default
DO $$ BEGIN
  BEGIN
    INSERT INTO backends.duckdb__sources VALUES ('unsupported','postgres','','bigquery_scan');
    RAISE EXCEPTION 'the source registry accepts an unsupported adapter';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
END $$;
DO $$ DECLARE entry regprocedure := 'backends.duckdb__provision_connections(jsonb)'::regprocedure; BEGIN
  IF EXISTS (SELECT FROM pg_proc p CROSS JOIN LATERAL aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a
    WHERE p.oid=entry AND a.grantee=0 AND a.privilege_type='EXECUTE')
    OR (SELECT prosecdef FROM pg_proc WHERE oid=entry) THEN
    RAISE EXCEPTION 'connection provisioning exposes elevated access';
  END IF;
END $$;
SELECT backends.duckdb__provision_connections('{"first":{"type":"bigquery","settings":{}}}');
DO $$ BEGIN
  IF EXISTS (SELECT FROM backends.duckdb__sources WHERE name IN ('second','identity'))
    OR NOT EXISTS (SELECT FROM backends.duckdb__sources WHERE name='ducklake' AND type='ducklake') THEN
    RAISE EXCEPTION 'provisioning retains removed connections or removes DuckLake';
  END IF;
END $$;
SELECT backends.duckdb__provision_connections('{}');
DO $$ BEGIN
  IF EXISTS (SELECT FROM backends.duckdb__sources WHERE name='first') THEN
    RAISE EXCEPTION 'empty provisioning retains a removed connection';
  END IF;
END $$;
\echo ok - owner-only provisioning replaces named connections and preserves DuckLake
SELECT backends.duckdb__provision_connections('{"first":{"type":"bigquery","settings":{}},"second":{"type":"bigquery","settings":{}}}');
CREATE FUNCTION pg_temp.connection_scan(text,jsonb) RETURNS SETOF record
AS '$libdir/pg_data_proxy','pg_data_proxy_backend_scan_rows' LANGUAGE c STABLE;
-- Native catalog metadata exercises attachment without a BigQuery data request or cloud token exchange.
-- Keep native queries after exception checks because DuckDB does not support savepoints.
SELECT duckdb.raw_query($q$CREATE OR REPLACE MACRO connection_catalog(catalog,ref) AS TABLE
  SELECT database_name AS id FROM duckdb_databases() WHERE database_name=catalog AND readonly$q$);
UPDATE backends.duckdb__sources SET scan_function='connection_catalog',
  load=format('LOAD bigquery; CREATE OR REPLACE SECRET %I (TYPE bigquery, ACCESS_TOKEN %L, SCOPE %L)',
    'data_proxy_source_'||name,'fixture-token-'||name,'bq://connection/'||name)
  WHERE name IN ('first','second');
UPDATE backends.duckdb__sources SET load=load||' -- trailing loader comment' WHERE name='first';
DO $$ DECLARE request jsonb; catalogs text[]; again text[]; secrets bigint; BEGIN
  request := '{"version":1,"table":{"schema":"default__plugin","name":"rows"},
    "columns":[{"name":"id","type":"VARCHAR"}],"policy":{"all":true},
    "sources":[{"name":"first","reference":"project.dataset.rows","include":[{"type":"all"}],"exclude":[]},
      {"name":"second","reference":"project.dataset.rows","include":[{"type":"all"}],"exclude":[]}]}'::jsonb;
  SELECT array_agg(id ORDER BY id) INTO catalogs FROM pg_temp.connection_scan('duckdb',request) rows(id text);
  SELECT array_agg(id ORDER BY id) INTO again FROM pg_temp.connection_scan('duckdb',request) rows(id text);
  SELECT r['n']::bigint INTO secrets FROM duckdb.query(
    'SELECT count(*) AS n FROM duckdb_secrets() WHERE name IN (''data_proxy_source_first'',''data_proxy_source_second'')') r;
  IF secrets<>2 THEN RAISE EXCEPTION 'a trailing comment skipped the second loader'; END IF;
  IF cardinality(catalogs) IS DISTINCT FROM 2 OR catalogs[1]=catalogs[2] OR catalogs IS DISTINCT FROM again THEN
    RAISE EXCEPTION 'native same-project attachments share an identity or fail repeated scans';
  END IF;
END $$;
SELECT duckdb.raw_query('DROP MACRO connection_catalog');
SELECT backends.duckdb__provision_connections('{"first":{"type":"bigquery","settings":{}}}');
DO $$ DECLARE loader text; remaining bigint; BEGIN
  SELECT load INTO STRICT loader FROM backends.duckdb__sources WHERE name='first';
  PERFORM duckdb.raw_query(loader);
  SELECT r['n']::bigint INTO remaining FROM duckdb.query(
    'SELECT count(*) AS n FROM duckdb_secrets() WHERE name=''data_proxy_source_first''') r;
  IF remaining<>0 THEN RAISE EXCEPTION 'workload identity retains the old credential secret'; END IF;
END $$;
\echo ok - native explicit-secret attachments isolate two connections and workload identity removes old credentials
ROLLBACK;
\o
SELECT 'pg_data_proxy named source connections passed';
