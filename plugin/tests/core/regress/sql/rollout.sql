\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages = warning;
\getenv core_fixtures PLUGIN_CORE_FIXTURES
\getenv migrations PLUGIN_MIGRATION_DIR
\ir :core_fixtures/../rollout/setup.sql
CREATE TABLE plugin_rollout.saved AS
SELECT plugin_rollout.snapshot() AS baseline,
  pg_get_functiondef('api.rows_fn()'::regprocedure) AS function_definition,
  pg_get_viewdef('api.rows'::regclass,true) AS view_definition,
  (SELECT relacl FROM pg_class WHERE oid='api.rows'::regclass) AS view_acl,
  (SELECT proacl FROM pg_proc WHERE oid='api.rows_fn()'::regprocedure) AS function_acl;
\ir :migrations/up.sql
\getenv shared_fixtures PLUGIN_SHARED_FIXTURES
\ir :shared_fixtures/sdk.sql
\ir :core_fixtures/../rollout/cutover.sql
DO $$ BEGIN
  IF plugin_rollout.snapshot() IS DISTINCT FROM (SELECT baseline FROM plugin_rollout.saved) THEN
    RAISE EXCEPTION 'cutover changed rows, owners, schemas or grants';
  END IF;
END $$;
\o
SET ROLE rollout_request;
SELECT id,payload FROM api.rows ORDER BY id;
RESET ROLE;
SET ROLE rollout_auditor;
SELECT id,payload FROM api.rows ORDER BY id;
RESET ROLE;
\o /dev/null
CREATE VIEW api.dependent AS SELECT * FROM api.rows;
\set schemas '{api}'
\set expect_blocked_rollback true
\set VERBOSITY sqlstate
\cd :core_fixtures/../rollout
\ir drop-foreign-tables.sql
\set VERBOSITY default
\unset expect_blocked_rollback
\set ON_ERROR_STOP on
DO $$ BEGIN
  IF to_regclass('api.alpha') IS NULL OR to_regclass('api.rows') IS NULL
    OR to_regclass('api.dependent') IS NULL THEN
    RAISE EXCEPTION 'blocked rollback was not atomic';
  END IF;
END $$;
DROP VIEW api.dependent;
\ir :core_fixtures/../rollout/drop-foreign-tables.sql
DO $$ BEGIN
  IF to_regclass('api.rows') IS NOT NULL OR to_regclass('api.alpha') IS NOT NULL
    OR to_regclass('api.unrelated') IS NULL OR to_regclass('rollout_other_scope.kept') IS NULL THEN
    RAISE EXCEPTION 'rollback dropped the wrong wrapper or schema';
  END IF;
END $$;
DO $$ DECLARE saved record; entry record; target text; BEGIN
  SELECT * INTO saved FROM plugin_rollout.saved;
  EXECUTE saved.function_definition;
  EXECUTE 'CREATE VIEW api.rows AS ' || saved.view_definition;
  REVOKE ALL ON FUNCTION api.rows_fn() FROM PUBLIC;
  FOR entry IN
    SELECT 'FUNCTION api.rows_fn()' AS object, * FROM aclexplode(saved.function_acl)
    UNION ALL SELECT 'TABLE api.rows', * FROM aclexplode(saved.view_acl)
  LOOP
    target := CASE WHEN entry.grantee = 0 THEN 'PUBLIC' ELSE quote_ident(pg_get_userbyid(entry.grantee)) END;
    EXECUTE format('GRANT %s ON %s TO %s%s',entry.privilege_type,entry.object,target,
      CASE WHEN entry.is_grantable THEN ' WITH GRANT OPTION' ELSE '' END);
  END LOOP;
END $$;
DROP FOREIGN TABLE rollout_other_scope.kept;
DROP SCHEMA rollout_other_scope;
DROP SERVER rollout_plugin;
\ir :migrations/down.sql
\ir :core_fixtures/../rollout/drop-foreign-tables.sql
DO $$ BEGIN
  IF plugin_rollout.snapshot() IS DISTINCT FROM (SELECT baseline FROM plugin_rollout.saved)
    OR EXISTS (SELECT FROM pg_extension WHERE extname='pg_data_proxy') THEN
    RAISE EXCEPTION 'rollback failed to restore the legacy snapshot';
  END IF;
END $$;
\o
SET ROLE rollout_request;
SELECT id,payload FROM api.rows ORDER BY id;
RESET ROLE;
\echo ok - migration cutover and rollback preserve serving, owners and grant options atomically
\o /dev/null
DROP SCHEMA api, plugin_rollout, data_proxy CASCADE;
DROP FUNCTION backends.rollout_read(jsonb);
DROP SERVER rollout_unrelated;
DROP FOREIGN DATA WRAPPER rollout_unrelated;
DROP ROLE rollout_request, rollout_auditor;
