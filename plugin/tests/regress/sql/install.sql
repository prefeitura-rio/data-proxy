\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on

-- =============================================================================
-- install: migration 38 installs pg_data_proxy and keeps the application intact.
--
-- Proves:
--   * The migration, not a fixture, installs pg_data_proxy 1.0.0 in data_proxy.
--   * The FDW, handler and validator belong to the extension owner. PUBLIC and the request
--     roles have no privilege on them. Application schemas, rows and grants stay unchanged.
--   * Replaying the migration's Up keeps the same extension (same OID).
--   * Up fails without extension control files (58P01) and for another migration owner (55000).
--   * A request role cannot create a server or a foreign table (42501).
--   * Down is refused while a foreign table depends on the extension (2BP01), and removes
--     the extension when nothing depends on it. Up then installs it again.
--
-- Needs:  the application fixture at migration 37, then 38 (plugin_install schema).
-- Output: each `ok - ...` line in expected/install.out is one passed group of checks.
-- =============================================================================

-- Silence query output. \echo labels still print, because \echo ignores \o.
\o /dev/null
SET client_min_messages=warning;

-- ==== Check: the migration installs the extension =============================


-- Require the migration, rather than a fixture, to install the extension.
DO $$
DECLARE installed record;
BEGIN
  SELECT e.extversion,e.extnamespace,e.extowner INTO installed FROM pg_extension e WHERE e.extname='pg_data_proxy';
  IF NOT FOUND THEN RAISE EXCEPTION 'migration did not install pg_data_proxy'; END IF;
  IF installed.extversion<>'1.0.0' OR installed.extnamespace<>'data_proxy'::regnamespace
    OR installed.extowner<>(SELECT oid FROM pg_roles WHERE rolname=current_user) THEN
    RAISE EXCEPTION 'incompatible migrated extension: %',installed;
  END IF;
END
$$;
\echo ok - the migration installs pg_data_proxy 1.0.0 in data_proxy, owned by the migration role

-- ==== Check: nothing else changes =============================================
-- Preserve application grants and rows while keeping extension DDL private.
DO $$
DECLARE role_name text; owner_oid oid;
BEGIN
  SELECT extowner INTO owner_oid FROM pg_extension WHERE extname='pg_data_proxy';
  IF NOT EXISTS(SELECT FROM pg_foreign_data_wrapper WHERE fdwname='pg_data_proxy' AND fdwowner=owner_oid) THEN
    RAISE EXCEPTION 'FDW owner differs from extension owner';
  END IF;
  IF to_regprocedure('data_proxy.pg_data_proxy_handler()') IS NULL
    OR to_regprocedure('data_proxy.pg_data_proxy_validator(text[],oid)') IS NULL THEN
    RAISE EXCEPTION 'missing handler or validator';
  END IF;
  IF (SELECT prorettype FROM pg_proc WHERE oid='data_proxy.pg_data_proxy_handler()'::regprocedure)<>'fdw_handler'::regtype
    OR (SELECT prorettype FROM pg_proc WHERE oid='data_proxy.pg_data_proxy_validator(text[],oid)'::regprocedure)<>'void'::regtype
    OR EXISTS(SELECT FROM pg_proc WHERE oid IN ('data_proxy.pg_data_proxy_handler()'::regprocedure,'data_proxy.pg_data_proxy_validator(text[],oid)'::regprocedure) AND proowner<>owner_oid) THEN
    RAISE EXCEPTION 'incorrect entry-point types or ownership';
  END IF;
  IF EXISTS(SELECT FROM pg_proc WHERE oid IN ('backends.duckdb(internal)'::regprocedure,'data_proxy.publish(text,text,jsonb)'::regprocedure,'api.files(text,text)'::regprocedure,
  'backends.duckdb__configure_ducklake(text,text,text,boolean,integer,text)'::regprocedure) AND proowner<>owner_oid) THEN
    RAISE EXCEPTION 'backend, publisher and extension have different owners';
  END IF;
  IF EXISTS(SELECT FROM plugin_install.before_schema b JOIN pg_namespace n ON n.oid=b.oid
    WHERE n.nspowner<>b.nspowner OR n.nspacl IS DISTINCT FROM b.nspacl) THEN
    RAISE EXCEPTION 'installation changed the application schema ACL';
  END IF;
  IF (SELECT count(*) FROM plugin_install.marker WHERE description='preserve this application row')<>1
    OR NOT has_table_privilege('dp_policy','plugin_install.marker','SELECT') THEN
    RAISE EXCEPTION 'installation changed unrelated data or grants';
  END IF;
  IF (SELECT count(*) FROM public.goose_db_version WHERE version_id=38 AND is_applied)<>1 THEN
    RAISE EXCEPTION 'migration 38 did not apply exactly once';
  END IF;
  IF EXISTS(SELECT FROM pg_proc p CROSS JOIN LATERAL aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a
    WHERE p.oid IN ('data_proxy.pg_data_proxy_handler()'::regprocedure,'data_proxy.pg_data_proxy_validator(text[],oid)'::regprocedure) AND a.grantee=0) THEN
    RAISE EXCEPTION 'PUBLIC retains entry-point privileges';
  END IF;
  FOREACH role_name IN ARRAY ARRAY['anon','user','dp_api','dp_policy','dp_admin','serving'] LOOP
    IF has_foreign_data_wrapper_privilege(role_name,'pg_data_proxy','USAGE')
      OR has_function_privilege(role_name,'data_proxy.pg_data_proxy_handler()','EXECUTE')
      OR has_function_privilege(role_name,'data_proxy.pg_data_proxy_validator(text[],oid)','EXECUTE') THEN
      RAISE EXCEPTION 'request role gained extension administration: %',role_name;
    END IF;
  END LOOP;
END
$$;
\echo ok - FDW, handler, validator, backend and publisher share the extension owner, and PUBLIC has no entry-point privilege
\echo ok - the request roles have no extension administration, and schema ACLs, rows and grants stay unchanged
\echo ok - migration 38 applied exactly once


-- ==== Check: Up is repeatable =================================================
-- Replaying the migration's own Up preserves the installed object identities.
\getenv fixtures PLUGIN_FIXTURES
SELECT oid AS extension_oid FROM pg_extension WHERE extname='pg_data_proxy' \gset
\ir :fixtures/install_up.sql
SELECT (oid=:'extension_oid'::oid) AS same_extension FROM pg_extension WHERE extname='pg_data_proxy' \gset
\if :same_extension
\else
\quit 1
\endif
\echo ok - replaying Up keeps the same extension OID

-- ==== Check: refusals =========================================================
-- Helper: require an exact SQLSTATE from a command.
CREATE FUNCTION plugin_install.error(command text,expected text) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  BEGIN EXECUTE command;
  EXCEPTION WHEN OTHERS THEN IF SQLSTATE=expected THEN RETURN; END IF; RAISE;
  END;
  RAISE EXCEPTION 'expected % from %',expected,command;
END
$$;
-- PostgreSQL 18 can hide extension control files without altering the container.
SET extension_control_path='/tmp';
SELECT plugin_install.error('SELECT plugin_install.apply_up()','58P01');
RESET extension_control_path;
\echo ok - Up fails with 58P01 when the extension control files are missing
GRANT USAGE ON SCHEMA plugin_install TO "user",anon;
CREATE SCHEMA plugin_install_untrusted AUTHORIZATION dp_api;
CREATE SERVER install_backend FOREIGN DATA WRAPPER pg_data_proxy;
SELECT plugin_test.publish('install_rows');
SELECT plugin_test.authenticate('all');
DO $$ BEGIN IF (SELECT count(*) FROM default__plugin.install_rows)<>7 THEN RAISE EXCEPTION 'owner could not use the migrated backend'; END IF; END $$;
\echo ok - the owner reads 7 rows through a published backend table
SET ROLE dp_api;
SELECT plugin_install.error('CREATE SERVER forbidden FOREIGN DATA WRAPPER pg_data_proxy','42501');
SELECT plugin_install.error('CREATE FOREIGN TABLE plugin_install_untrusted.forbidden(id bigint) SERVER install_backend OPTIONS(backends ''duckdb:ducklake'')','42501');
\echo ok - the request role dp_api cannot create a server or a foreign table (42501)
RESET ROLE;
SELECT plugin_install.error('DROP EXTENSION pg_data_proxy','2BP01');
DO $$ BEGIN IF to_regclass('default__plugin.install_rows') IS NULL OR NOT EXISTS(SELECT FROM pg_extension WHERE extname='pg_data_proxy') THEN RAISE EXCEPTION
  'rollback removed a dependent object'; END IF; END $$;
\echo ok - DROP EXTENSION fails with 2BP01 while a foreign table depends on it, and removes nothing
-- A different migration owner must not silently adopt an existing installation.
CREATE ROLE plugin_install_other_owner SUPERUSER NOLOGIN;
SET ROLE plugin_install_other_owner;
SELECT plugin_install.error('SELECT plugin_install.apply_up()','55000');
RESET ROLE;
\echo ok - a different migration owner is refused with 55000
DROP ROLE plugin_install_other_owner;
DROP FOREIGN TABLE default__plugin.install_rows;
DELETE FROM data_proxy.meta WHERE table_name = 'install_rows';
DROP SERVER install_backend;
DROP SERVER data_proxy;
DROP SCHEMA plugin_install_untrusted;


-- ==== Check: Down, then Up ====================================================
-- The exact Down and Up statements work once dependent serving objects are absent.
DROP EXTENSION pg_data_proxy_duckdb;
\ir :fixtures/install_down.sql
DO $$ BEGIN IF EXISTS(SELECT FROM pg_extension WHERE extname='pg_data_proxy') THEN RAISE EXCEPTION 'Down retained the extension'; END IF; END $$;
\ir :fixtures/install_up.sql
CREATE EXTENSION pg_data_proxy_duckdb;
DO $$ BEGIN
  IF NOT EXISTS(SELECT FROM pg_extension WHERE extname='pg_data_proxy' AND extversion='1.0.0') THEN RAISE EXCEPTION 'Up did not reinstall the extension'; END IF;
  IF (SELECT count(*) FROM plugin_install.marker)<>1 THEN RAISE EXCEPTION 'rollback deleted unrelated data'; END IF;
  IF EXISTS(SELECT FROM plugin_install.before_schema b JOIN pg_namespace n ON n.oid=b.oid WHERE n.nspacl IS DISTINCT FROM b.nspacl) THEN RAISE EXCEPTION 'rollback changed schema grants'; END IF;
END $$;
\echo ok - Down removes the extension, Up installs it again, and unrelated data and schema grants stay

-- ==== Cleanup =================================================================
DROP FUNCTION plugin_install.apply_up(),plugin_install.error(text,text);
\o
SELECT 'pg_data_proxy installation passed';
