{% from "postgres/macros.sql" import sql_literal %}
-- =============================================================================
-- setup: the application fixture of the plugin regression tests.
--
-- `scripts/plugin.nu prepare` renders this file with minijinja and runs it once
-- in the database pg_data_proxy_regress, after the production migrations.
--
-- It builds, in this order:
--   1. A DuckLake catalog on S3 with one table, writer.rows, in two snapshots.
--   2. A native PostgreSQL table, plugin_test.reference, with the same rows.
--      The tests compare the foreign tables with this table.
--   3. Row policies for the subjects `all` and `restricted`.
--   4. `plugin_test.authenticate`, which sets the request identity.
--
-- The rows (the same ones in DuckLake and in plugin_test.reference):
--
--   id                    flag   name     amount  payload                       stamp                snapshot
--   1                     true   alpha    1.25    {"text":"á","items":[1,null]}  2026-01-02 03:04:05  first
--   2                     false  beta     NULL    NULL                          NULL                 first
--   3                     NULL   charlie  -3.75   [1,2]                         2026-01-03 03:04:05  first
--   4                     true   delta    2.50    NULL                          NULL                 second
--   NULL                  true   null-id  NULL    NULL                          NULL                 second
--   -9223372036854775808  false  minimum  0       NULL                          NULL                 second
--   9223372036854775807   NULL   maximum  0       NULL                          NULL                 second
--
-- Snapshot `first` holds rows 1 to 3. Snapshot `second` holds all 7 rows.
-- The input values are the template variables endpoint, access_key, secret_key,
-- port, catalog_database, catalog_url, data_path and schema.
-- =============================================================================

CREATE SCHEMA plugin_test;

-- Names of the two DuckLake snapshots, so that tests can pin a request to one.
CREATE TABLE plugin_test.snapshots(name text PRIMARY KEY, id bigint NOT NULL);


-- ==== 1a. S3 server and credentials for DuckDB ===============================

CREATE SERVER plugin_test_s3 TYPE 's3' FOREIGN DATA WRAPPER duckdb OPTIONS (
  endpoint {{ sql_literal(endpoint) }},
  url_style 'path',
  use_ssl 'false',
  region 'us-east-1'
);
CREATE USER MAPPING FOR CURRENT_USER SERVER plugin_test_s3 OPTIONS (
  key_id {{ sql_literal(access_key) }},
  secret {{ sql_literal(secret_key) }}
);


-- ==== 1b. DuckLake catalog in PostgreSQL =====================================

SELECT duckdb.raw_query('LOAD httpfs; LOAD postgres_scanner; LOAD ducklake');

-- The secret that points DuckLake at its catalog database.
SELECT duckdb.raw_query('CREATE OR REPLACE PERSISTENT SECRET ducklake_catalog_pg ('
  || 'TYPE postgres, HOST ''127.0.0.1'', PORT {{ port }}, '
  || 'DATABASE ''{{ catalog_database }}'', USER ''test'', PASSWORD ''test'')');
SELECT duckdb.raw_query('CREATE OR REPLACE PERSISTENT SECRET ducklake_catalog ('
  || 'TYPE ducklake, METADATA_PATH '''', '
  || 'METADATA_PARAMETERS MAP {''TYPE'': ''postgres'', ''SECRET'': ''ducklake_catalog_pg''})');

-- Attach the writer connection and create the table. Inlining is off, so rows go to Parquet files.
SELECT duckdb.raw_query($duck$
ATTACH 'ducklake:postgres:{{ catalog_url }}' AS writer (
  DATA_PATH '{{ data_path }}',
  DATA_INLINING_ROW_LIMIT 0,
  DUCKLAKE_VERSION '1.1',
  METADATA_SCHEMA '{{ schema }}'
);
CREATE TABLE writer.rows(
  id BIGINT,
  flag BOOLEAN,
  name VARCHAR,
  amount DECIMAL(18,2),
  payload VARIANT,
  stamp TIMESTAMP
);
$duck$);


-- ==== 1c. Snapshot "first": rows 1 to 3 ======================================

SELECT duckdb.raw_query($duck$
INSERT INTO writer.rows VALUES
  (1, true,  'alpha',   1.25, {'text':'á','items':[1,NULL]}::VARIANT, TIMESTAMP '2026-01-02 03:04:05'),
  (2, false, 'beta',    NULL, NULL,                                  NULL),
  (3, NULL,  'charlie', -3.75, [1,2]::VARIANT,                       TIMESTAMP '2026-01-03 03:04:05');
$duck$);
INSERT INTO plugin_test.snapshots
SELECT 'first', r['id']::bigint
FROM duckdb.query('SELECT id FROM writer.current_snapshot()') r;


-- ==== 1d. Snapshot "second": adds NULL and the int64 limits =================

SELECT duckdb.raw_query($duck$
INSERT INTO writer.rows VALUES
  (4,                    true,  'delta',   2.50, NULL, NULL),
  (NULL,                 true,  'null-id', NULL, NULL, NULL),
  (-9223372036854775808, false, 'minimum', 0,    NULL, NULL),
  (9223372036854775807,  NULL,  'maximum', 0,    NULL, NULL);
$duck$);
INSERT INTO plugin_test.snapshots
SELECT 'second', r['id']::bigint
FROM duckdb.query('SELECT id FROM writer.current_snapshot()') r;

-- A second table with the rows that a partial source covers: NULL id, id < 1 and id >= 4.
-- The tests use it to model a fallback source with disjoint coverage.
SELECT duckdb.raw_query($duck$
CREATE TABLE writer.rows_partial AS
SELECT * FROM writer.rows WHERE id IS NULL OR id < 1 OR id >= 4
$duck$);


-- ==== 2. Native reference table ==============================================

CREATE TABLE plugin_test.reference(
  id bigint,
  flag boolean,
  name text,
  amount numeric,
  payload jsonb,
  stamp timestamp
);
INSERT INTO plugin_test.reference VALUES
  (1,                      true,  'alpha',   1.25,  '{"text":"á","items":[1,null]}', '2026-01-02 03:04:05'),
  (2,                      false, 'beta',    NULL,  NULL,                           NULL),
  (3,                      NULL,  'charlie', -3.75, '[1,2]',                        '2026-01-03 03:04:05'),
  (4,                      true,  'delta',   2.50,  NULL,                           NULL),
  (NULL,                   true,  'null-id', NULL,  NULL,                           NULL),
  ('-9223372036854775808', false, 'minimum', 0,     NULL,                           NULL),
  ('9223372036854775807',  NULL,  'maximum', 0,     NULL,                           NULL);


-- ==== 3. Application state and row policies ==================================

-- Register one full source for the table default__plugin.rows.
INSERT INTO data_proxy.state
VALUES ('p.default__plugin.rows', '{"strategy":"full","signature":"plugin-fixture"}');

-- Subject `all` reads every row. Subject `restricted` reads only id = 1.
-- Any other subject, such as `denied`, has no policy and reads nothing.
INSERT INTO access.policies(subject, scope, unit_type, unit_id) VALUES
  ('all',        'default.plugin', '*',  '*'),
  ('restricted', 'default.plugin', 'id', '1');

GRANT USAGE ON SCHEMA plugin_test TO "user";
GRANT SELECT ON plugin_test.snapshots, plugin_test.reference TO "user";


-- ==== 4. Request identity ====================================================

-- Set the claims that a request carries, then read the permissions of the real role.
-- Arguments: the subject, the role (default dp_api), the project (default) and the
-- schema scope (default__plugin). RBAC itself runs unchanged.
CREATE FUNCTION plugin_test.authenticate(
  subject text,
  role_name text DEFAULT 'dp_api',
  project text DEFAULT 'default',
  scopes text DEFAULT ',default__plugin,'
) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('app.claim_sub', subject, false);
  PERFORM set_config('rbac.project', project, false);
  PERFORM set_config('app.claim_project', project, false);
  PERFORM set_config('rbac.schemas',
    string_to_array(trim(BOTH ',' FROM scopes), ',')::text, false);
  PERFORM set_config('app.claim_role', role_name, false);
  PERFORM set_config('rbac.permissions',
    coalesce((SELECT permissions::text FROM rbac.roles WHERE name = role_name), ''), false);
END
$$;
GRANT EXECUTE ON FUNCTION plugin_test.authenticate(text, text, text, text) TO "user";
