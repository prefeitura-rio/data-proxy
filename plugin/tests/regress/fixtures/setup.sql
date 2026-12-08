{% from "postgres/macros.sql" import sql_literal %}
CREATE SCHEMA plugin_test;
CREATE TABLE plugin_test.snapshots(name text PRIMARY KEY, id bigint NOT NULL);
CREATE SERVER plugin_test_s3 TYPE 's3' FOREIGN DATA WRAPPER duckdb OPTIONS (
  endpoint {{ sql_literal(endpoint) }}, url_style 'path', use_ssl 'false', region 'us-east-1'
);
CREATE USER MAPPING FOR CURRENT_USER SERVER plugin_test_s3 OPTIONS (
  key_id {{ sql_literal(access_key) }}, secret {{ sql_literal(secret_key) }}
);
SELECT duckdb.raw_query('LOAD httpfs; LOAD postgres_scanner; LOAD ducklake');
SELECT duckdb.raw_query('CREATE OR REPLACE PERSISTENT SECRET ducklake_catalog_pg (' ||
  'TYPE postgres, HOST ''127.0.0.1'', PORT {{ port }}, DATABASE ''{{ catalog_database }}'', USER ''test'', PASSWORD ''test'')');
SELECT duckdb.raw_query('CREATE OR REPLACE PERSISTENT SECRET ducklake_catalog (' ||
  'TYPE ducklake, METADATA_PATH '''', METADATA_PARAMETERS MAP {''TYPE'': ''postgres'', ''SECRET'': ''ducklake_catalog_pg''})');
SELECT duckdb.raw_query($duck$
ATTACH 'ducklake:postgres:{{ catalog_url }}' AS writer (
  DATA_PATH '{{ data_path }}', DATA_INLINING_ROW_LIMIT 0, DUCKLAKE_VERSION '1.1', METADATA_SCHEMA '{{ schema }}'
);
CREATE TABLE writer.rows(id BIGINT, flag BOOLEAN, name VARCHAR, amount DECIMAL(18,2), payload VARIANT, stamp TIMESTAMP);
$duck$);
SELECT duckdb.raw_query($duck$
INSERT INTO writer.rows VALUES
  (1,true,'alpha',1.25,{'text':'á','items':[1,NULL]}::VARIANT,TIMESTAMP '2026-01-02 03:04:05'),
  (2,false,'beta',NULL,NULL,NULL),
  (3,NULL,'charlie',-3.75,[1,2]::VARIANT,TIMESTAMP '2026-01-03 03:04:05');
$duck$);
INSERT INTO plugin_test.snapshots SELECT 'first', r['id']::bigint FROM duckdb.query('SELECT id FROM writer.current_snapshot()') r;
SELECT duckdb.raw_query($duck$
INSERT INTO writer.rows VALUES
  (4,true,'delta',2.50,NULL,NULL), (NULL,true,'null-id',NULL,NULL,NULL),
  (-9223372036854775808,false,'minimum',0,NULL,NULL), (9223372036854775807,NULL,'maximum',0,NULL,NULL);
$duck$);
INSERT INTO plugin_test.snapshots SELECT 'second', r['id']::bigint FROM duckdb.query('SELECT id FROM writer.current_snapshot()') r;
SELECT duckdb.raw_query('CREATE TABLE writer.rows_partial AS SELECT * FROM writer.rows WHERE id IS NULL OR id<1 OR id>=4');
CREATE TABLE plugin_test.reference(id bigint, flag boolean, name text, amount numeric, payload jsonb, stamp timestamp);
INSERT INTO plugin_test.reference VALUES
  (1,true,'alpha',1.25,'{"text":"á","items":[1,null]}','2026-01-02 03:04:05'),
  (2,false,'beta',NULL,NULL,NULL), (3,NULL,'charlie',-3.75,'[1,2]','2026-01-03 03:04:05'),
  (4,true,'delta',2.50,NULL,NULL), (NULL,true,'null-id',NULL,NULL,NULL),
  ('-9223372036854775808',false,'minimum',0,NULL,NULL), ('9223372036854775807',NULL,'maximum',0,NULL,NULL);
INSERT INTO data_proxy.state VALUES ('p.default__plugin.rows', '{"strategy":"full","signature":"plugin-fixture"}');
INSERT INTO access.policy(subject,scope,unit_type,unit_id) VALUES
  ('all','default.plugin','*','*'), ('restricted','default.plugin','id','1');
GRANT USAGE ON SCHEMA plugin_test TO "user";
GRANT SELECT ON plugin_test.snapshots, plugin_test.reference TO "user";

-- Apply actual role permission records and token scope without replacing RBAC logic.
CREATE FUNCTION plugin_test.authenticate(subject text, role_name text DEFAULT 'dp_api', project text DEFAULT 'default', scopes text DEFAULT ',default__plugin,')
RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('app.claim_sub', subject, false);
  PERFORM set_config('rbac.project', project, false);
  PERFORM set_config('app.claim_project', project, false);
  PERFORM set_config('rbac.schemas', scopes, false);
  PERFORM set_config('app.claim_role', role_name, false);
  PERFORM set_config('rbac.permissions', coalesce((SELECT wrapped FROM rbac.roles WHERE name=role_name),''), false);
END
$$;
GRANT EXECUTE ON FUNCTION plugin_test.authenticate(text,text,text,text) TO "user";
