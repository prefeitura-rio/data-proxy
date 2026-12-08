\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages=warning;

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
  IF EXISTS(SELECT FROM pg_proc WHERE oid IN ('data_proxy.read_plugin(jsonb)'::regprocedure,'data_proxy.agg_plugin(jsonb)'::regprocedure) AND proowner<>owner_oid) THEN
    RAISE EXCEPTION 'generated readers and extension have different owners';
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

-- Replaying the migration's own Up preserves the installed object identities.
\getenv fixtures PLUGIN_FIXTURES
SELECT oid AS extension_oid FROM pg_extension WHERE extname='pg_data_proxy' \gset
\ir :fixtures/install_up.sql
SELECT (oid=:'extension_oid'::oid) AS same_extension FROM pg_extension WHERE extname='pg_data_proxy' \gset
\if :same_extension
\else
\quit 1
\endif

-- Refuse destructive rollback without silently accepting any other error.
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
GRANT USAGE ON SCHEMA plugin_install TO "user",anon;
CREATE SCHEMA plugin_install_untrusted AUTHORIZATION dp_api;
CREATE SERVER install_reader FOREIGN DATA WRAPPER pg_data_proxy;
CREATE FOREIGN TABLE plugin_install.owner_rows(id bigint,flag boolean,name text,amount numeric,payload jsonb,stamp timestamp)
SERVER install_reader OPTIONS(read_function 'data_proxy.read_plugin');
SELECT plugin_test.authenticate('all');
DO $$ BEGIN IF (SELECT count(*) FROM plugin_install.owner_rows)<>7 THEN RAISE EXCEPTION 'owner could not use the migrated reader'; END IF; END $$;
SET ROLE dp_api;
SELECT plugin_install.error('CREATE SERVER forbidden FOREIGN DATA WRAPPER pg_data_proxy','42501');
SELECT plugin_install.error('CREATE FOREIGN TABLE plugin_install_untrusted.forbidden(id bigint) SERVER install_reader OPTIONS(read_function ''data_proxy.read_plugin'')','42501');
RESET ROLE;
SELECT plugin_install.error('DROP EXTENSION pg_data_proxy','2BP01');
DO $$ BEGIN IF to_regclass('plugin_install.owner_rows') IS NULL OR NOT EXISTS(SELECT FROM pg_extension WHERE extname='pg_data_proxy') THEN RAISE EXCEPTION 'rollback removed a dependent object'; END IF; END $$;
-- A different migration owner must not silently adopt an existing installation.
CREATE ROLE plugin_install_other_owner SUPERUSER NOLOGIN;
SET ROLE plugin_install_other_owner;
SELECT plugin_install.error('SELECT plugin_install.apply_up()','55000');
RESET ROLE;
DROP ROLE plugin_install_other_owner;
DROP FOREIGN TABLE plugin_install.owner_rows;
DROP SERVER install_reader;
DROP SCHEMA plugin_install_untrusted;

-- The exact Down and Up statements work once dependent serving objects are absent.
\ir :fixtures/install_down.sql
DO $$ BEGIN IF EXISTS(SELECT FROM pg_extension WHERE extname='pg_data_proxy') THEN RAISE EXCEPTION 'Down retained the extension'; END IF; END $$;
\ir :fixtures/install_up.sql
DO $$ BEGIN
  IF NOT EXISTS(SELECT FROM pg_extension WHERE extname='pg_data_proxy' AND extversion='1.0.0') THEN RAISE EXCEPTION 'Up did not reinstall the extension'; END IF;
  IF (SELECT count(*) FROM plugin_install.marker)<>1 THEN RAISE EXCEPTION 'rollback deleted unrelated data'; END IF;
  IF EXISTS(SELECT FROM plugin_install.before_schema b JOIN pg_namespace n ON n.oid=b.oid WHERE n.nspacl IS DISTINCT FROM b.nspacl) THEN RAISE EXCEPTION 'rollback changed schema grants'; END IF;
END $$;
DROP FUNCTION plugin_install.apply_up(),plugin_install.error(text,text);
\o
SELECT 'pg_data_proxy installation passed';
