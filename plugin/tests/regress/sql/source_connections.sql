\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages=warning;
CREATE TEMP TABLE saved_connections AS SELECT * FROM backends.duckdb__sources;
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
  "bq-prod":{"type":"bigquery","settings":{},"credentialsDirectory":"/sources/bq-prod"},
  "second":{"type":"bigquery","settings":{},"credentialsDirectory":"/sources/second"},
  "identity":{"type":"bigquery","settings":{},"credentialsDirectory":null}
}');
DO $$ DECLARE first_load text; second_load text; BEGIN
  SELECT load INTO STRICT first_load FROM backends.duckdb__sources WHERE name='bq-prod' AND type='bigquery' AND scan_function='bigquery_scan';
  SELECT load INTO STRICT second_load FROM backends.duckdb__sources WHERE name='second' AND type='bigquery' AND scan_function='bigquery_scan';
  IF first_load=second_load OR position('/sources/bq-prod/key.json' IN first_load)=0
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
SELECT backends.duckdb__provision_connections('{"bq-prod":{"type":"bigquery","settings":{}}}');
DO $$ BEGIN
  IF EXISTS (SELECT FROM backends.duckdb__sources WHERE name IN ('second','identity'))
    OR NOT EXISTS (SELECT FROM backends.duckdb__sources WHERE name='ducklake' AND type='ducklake') THEN
    RAISE EXCEPTION 'provisioning retains removed connections or removes DuckLake';
  END IF;
END $$;
SELECT backends.duckdb__provision_connections('{}');
DO $$ BEGIN
  IF EXISTS (SELECT FROM backends.duckdb__sources WHERE name='bq-prod') THEN
    RAISE EXCEPTION 'empty provisioning retains a removed connection';
  END IF;
END $$;
\echo ok - owner-only provisioning replaces named connections and preserves DuckLake
SELECT backends.duckdb__provision_connections('{"bq-prod":{"type":"bigquery","settings":{}},"second":{"type":"bigquery","settings":{}}}');
-- Native catalog metadata exercises attachment without a BigQuery data request or cloud token exchange.
-- Keep native queries after exception checks because DuckDB does not support savepoints.
SELECT duckdb.raw_query($q$CREATE OR REPLACE MACRO connection_catalog(catalog,ref) AS TABLE
  SELECT database_name AS id FROM duckdb_databases() WHERE database_name=catalog AND readonly$q$);
UPDATE backends.duckdb__sources SET scan_function='connection_catalog',
  load=format('LOAD bigquery; CREATE OR REPLACE SECRET %I (TYPE bigquery, ACCESS_TOKEN %L, SCOPE %L)',
    'data_proxy_source_'||name,'fixture-token-'||name,'bq://connection/'||name)
  WHERE name IN ('bq-prod','second');
UPDATE backends.duckdb__sources SET load=load||' -- trailing loader comment' WHERE name='bq-prod';
SELECT plugin_test.authenticate('all');
SELECT data_proxy.publish('default__plugin','connection_first','{
 "source":"p.default__plugin.connection_first","scope":"default.plugin.rows","claim":"app.claim_sub","settings":{},"rls":[],
 "columns":[{"name":"id","type":"text","source_type":"VARCHAR"}],
 "backends":[{"backend":"duckdb","source":"bq-prod","reference":"project.dataset.rows"}]}');
SELECT data_proxy.publish('default__plugin','connection_second','{
 "source":"p.default__plugin.connection_second","scope":"default.plugin.rows","claim":"app.claim_sub","settings":{},"rls":[],
 "columns":[{"name":"id","type":"text","source_type":"VARCHAR"}],
 "backends":[{"backend":"duckdb","source":"second","reference":"project.dataset.rows"}]}');
SELECT data_proxy.publish('default__plugin','connection_bad','{
 "source":"p.default__plugin.connection_bad","scope":"default.plugin.rows","claim":"app.claim_sub","settings":{},"rls":[],
 "columns":[{"name":"id","type":"text","source_type":"VARCHAR"}],
 "backends":[{"backend":"duckdb","source":"bq-prod","reference":"project.dataset.rows"}]}');
CREATE TEMP TABLE connection_names AS
SELECT 'bq-prod' AS name,id AS catalog FROM default__plugin.connection_first
UNION ALL SELECT 'second',id FROM default__plugin.connection_second;
DO $$ DECLARE catalogs text[]; again text[]; secrets bigint; BEGIN
 SELECT array_agg(catalog ORDER BY catalog) INTO catalogs FROM connection_names;
 SELECT array_agg(id ORDER BY id) INTO again FROM (
  SELECT id FROM default__plugin.connection_first UNION ALL SELECT id FROM default__plugin.connection_second) rows;
 SELECT r['n']::bigint INTO secrets FROM duckdb.query(
  'SELECT count(*) AS n FROM duckdb_secrets() WHERE name IN (''data_proxy_source_bq-prod'',''data_proxy_source_second'')') r;
 IF secrets<>2 OR cardinality(catalogs) IS DISTINCT FROM 2 OR catalogs[1]=catalogs[2] OR catalogs IS DISTINCT FROM again THEN
  RAISE EXCEPTION 'same-project attachments share an identity or fail repeated scans';
 END IF;
END $$;
SELECT data_proxy.publish('default__plugin','connection_union','{
 "source":"p.default__plugin.connection_union","scope":"default.plugin.rows","claim":"app.claim_sub","settings":{},"rls":[],
 "columns":[{"name":"id","type":"text","source_type":"VARCHAR"}],
 "backends":[{"backend":"duckdb","source":"bq-prod","reference":"project.dataset.rows","coverage":"synced"},
 {"backend":"duckdb","source":"second","reference":"project.dataset.rows"}]}');
INSERT INTO data_proxy.state SELECT 'p.default__plugin.connection_union',jsonb_build_object('partitions',
 jsonb_build_object('bq-prod',jsonb_build_object('selection',jsonb_build_object(
 'type','range','column','id','lower',catalog,'upper',catalog||'~')))) FROM connection_names WHERE name='bq-prod';
DO $$ BEGIN
 IF (SELECT count(*) FROM default__plugin.connection_union)<>2 THEN
  RAISE EXCEPTION 'a trailing loader comment skipped the second loader';
 END IF;
END $$;
UPDATE backends.duckdb__sources SET load=load||E'\n-- changed credentials revision' WHERE name='bq-prod';
DO $$ BEGIN
 IF (SELECT id FROM default__plugin.connection_first)=(SELECT catalog FROM connection_names WHERE name='bq-prod') THEN
  RAISE EXCEPTION 'credential changes retain the old attachment';
 END IF;
END $$;
\set VERBOSITY sqlstate
ALTER FOREIGN TABLE default__plugin.connection_bad OPTIONS(SET backends 'duckdb:missing');
UPDATE data_proxy.meta SET backends=jsonb_set(backends,'{0,source}','"missing"') WHERE table_name='connection_bad';
\set ON_ERROR_STOP off
SELECT * FROM default__plugin.connection_bad;
\set observed :SQLSTATE
\set ON_ERROR_STOP on
SELECT :'observed'='22023' AS rejected \gset
\if :rejected
\else
 DO $$ BEGIN RAISE EXCEPTION 'unknown connection succeeded'; END $$;
\endif
ALTER FOREIGN TABLE default__plugin.connection_bad OPTIONS(SET backends 'duckdb:bigquery');
UPDATE data_proxy.meta SET backends=jsonb_set(backends,'{0,source}','"bigquery"') WHERE table_name='connection_bad';
\set ON_ERROR_STOP off
SELECT * FROM default__plugin.connection_bad;
\set observed :SQLSTATE
\set ON_ERROR_STOP on
SELECT :'observed'='22023' AS rejected \gset
\if :rejected
\else
 DO $$ BEGIN RAISE EXCEPTION 'unknown connection succeeded'; END $$;
\endif
ALTER FOREIGN TABLE default__plugin.connection_bad OPTIONS(SET backends 'duckdb:bq-prod');
UPDATE data_proxy.meta SET backends=jsonb_set(backends,'{0,source}','"bq-prod"') WHERE table_name='connection_bad';
UPDATE data_proxy.meta SET backends=jsonb_set(backends,'{0,reference}','"project.dataset"') WHERE table_name='connection_bad';
\set ON_ERROR_STOP off
SELECT * FROM default__plugin.connection_bad;
\set observed :SQLSTATE
\set ON_ERROR_STOP on
SELECT :'observed'='22023' AS rejected \gset
\if :rejected
\else
 DO $$ BEGIN RAISE EXCEPTION 'invalid BigQuery reference succeeded'; END $$;
\endif
UPDATE data_proxy.meta SET backends=jsonb_set(backends,'{0,reference}','"project.dataset.rows.extra"') WHERE table_name='connection_bad';
\set ON_ERROR_STOP off
SELECT * FROM default__plugin.connection_bad;
\set observed :SQLSTATE
\set ON_ERROR_STOP on
SELECT :'observed'='22023' AS rejected \gset
\if :rejected
\else
 DO $$ BEGIN RAISE EXCEPTION 'invalid BigQuery reference succeeded'; END $$;
\endif
UPDATE data_proxy.meta SET backends=jsonb_set(backends,'{0,reference}','"project dataset.rows"') WHERE table_name='connection_bad';
\set ON_ERROR_STOP off
SELECT * FROM default__plugin.connection_bad;
\set observed :SQLSTATE
\set ON_ERROR_STOP on
SELECT :'observed'='22023' AS rejected \gset
\if :rejected
\else
 DO $$ BEGIN RAISE EXCEPTION 'invalid BigQuery reference succeeded'; END $$;
\endif
UPDATE data_proxy.meta SET backends=jsonb_set(backends,'{0,reference}','"project=other.dataset.rows"') WHERE table_name='connection_bad';
\set ON_ERROR_STOP off
SELECT * FROM default__plugin.connection_bad;
\set observed :SQLSTATE
\set ON_ERROR_STOP on
SELECT :'observed'='22023' AS rejected \gset
\if :rejected
\else
 DO $$ BEGIN RAISE EXCEPTION 'invalid BigQuery reference succeeded'; END $$;
\endif
\set VERBOSITY default
\echo ok - scans isolate connections, refresh credentials and reject unknown names and invalid references
DROP FOREIGN TABLE default__plugin.connection_first,default__plugin.connection_second,default__plugin.connection_union,default__plugin.connection_bad;
DELETE FROM data_proxy.meta WHERE table_name LIKE 'connection_%';
DELETE FROM data_proxy.state WHERE table_name='p.default__plugin.connection_union';
DROP TABLE connection_names;
SELECT duckdb.raw_query('DROP MACRO connection_catalog');
SELECT backends.duckdb__provision_connections('{"bq-prod":{"type":"bigquery","settings":{}}}');
DO $$ DECLARE loader text; remaining bigint; BEGIN
  SELECT load INTO STRICT loader FROM backends.duckdb__sources WHERE name='bq-prod';
  PERFORM duckdb.raw_query(loader);
  SELECT r['n']::bigint INTO remaining FROM duckdb.query(
    'SELECT count(*) AS n FROM duckdb_secrets() WHERE name=''data_proxy_source_bq-prod''') r;
  IF remaining<>0 THEN RAISE EXCEPTION 'workload identity retains the old credential secret'; END IF;
END $$;
\echo ok - native explicit-secret attachments isolate two connections and workload identity removes old credentials
DELETE FROM backends.duckdb__sources;
INSERT INTO backends.duckdb__sources SELECT * FROM saved_connections;
DROP TABLE saved_connections;
\o
SELECT 'pg_data_proxy named source connections passed';
