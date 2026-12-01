-- +goose Up
-- noqa: disable=PRS,CP02,LT05
-- Moves the configuration from the schema console into the schema config, so the console
-- and the Terraform provider use the same endpoints. The tables projects, schemas, tables
-- and rls, the view catalog and their functions move, and config_history becomes
-- config.audit, which records the projects too. A function keeps the text of its body
-- when an object moves, so the migration rewrites each body that names a moved object.
-- The runs, the schedules and their controls stay in console. Down moves everything back.

CREATE SCHEMA config;

COMMENT ON SCHEMA config IS
'The sync configuration: projects, schemas, tables, row rules and the audit of their changes.';

ALTER TABLE console.projects SET SCHEMA config;
ALTER TABLE console.schemas SET SCHEMA config;
ALTER TABLE console.tables SET SCHEMA config;
ALTER TABLE console.rls SET SCHEMA config;
ALTER TABLE console.config_history SET SCHEMA config;
ALTER VIEW console.catalog SET SCHEMA config;

ALTER TABLE config.config_history RENAME TO audit;
ALTER SEQUENCE config.config_history_id_seq RENAME TO audit_id_seq;
ALTER INDEX config.config_history_pkey RENAME TO audit_pkey;
ALTER INDEX config.config_history_by_time RENAME TO audit_by_time;
ALTER TABLE config.audit RENAME CONSTRAINT config_history_action_check TO audit_action_check;
ALTER TABLE config.audit DROP CONSTRAINT config_history_object_check;
ALTER TABLE config.audit ADD CONSTRAINT audit_object_check
CHECK (object IN ('projects', 'schemas', 'tables', 'rls'));

ALTER FUNCTION console.config() SET SCHEMA config;
ALTER FUNCTION console.sync_config() SET SCHEMA config;
ALTER FUNCTION console.export_config() SET SCHEMA config;
ALTER FUNCTION console.import_config(jsonb) SET SCHEMA config;
ALTER FUNCTION console.import_preview(jsonb) SET SCHEMA config;
ALTER FUNCTION console.import_schemas(jsonb) SET SCHEMA config;
ALTER FUNCTION console.rules() SET SCHEMA config;
ALTER FUNCTION console.replace_rls(text, jsonb) SET SCHEMA config;
ALTER FUNCTION console.scopes() SET SCHEMA config;
ALTER FUNCTION console.mine_table(text) SET SCHEMA config;
ALTER FUNCTION console.record_change() SET SCHEMA config;
ALTER FUNCTION console.stamp() SET SCHEMA config;
ALTER FUNCTION console.require_claim() SET SCHEMA config;
ALTER FUNCTION console.keep_claim() SET SCHEMA config;
ALTER FUNCTION console.name_schema() SET SCHEMA config;
ALTER FUNCTION console.keep_name() SET SCHEMA config;
ALTER FUNCTION console.order_rls() SET SCHEMA config;
ALTER FUNCTION console.enqueue_once() SET SCHEMA config;
ALTER FUNCTION console.keep_history() SET SCHEMA config;
ALTER FUNCTION console.refuse_truncate() SET SCHEMA config;

-- A body names its objects as text, so each function that still says console.<moved name> gets a new body.
-- +goose StatementBegin
DO $rewrite$
DECLARE
    v_function record;
    v_old text;
    v_new text;
BEGIN
    FOR v_function IN
        SELECT p.oid
        FROM pg_catalog.pg_proc AS p
        INNER JOIN pg_catalog.pg_namespace AS n ON p.pronamespace = n.oid
        WHERE
            n.nspname IN ('console', 'config', 'data_proxy', 'rbac', 'access')
            AND p.prokind IN ('f', 'p')
            AND p.prosrc ~ 'console\.(projects|schemas|tables|rls|catalog|config_history|config|sync_config|export_config|import_config|import_preview|import_schemas|rules|replace_rls|scopes|mine_table|record_change|stamp|require_claim|keep_claim|name_schema|keep_name|order_rls|enqueue_once|keep_history|refuse_truncate)\y'
    LOOP
        v_old := pg_catalog.pg_get_functiondef(v_function.oid);
        v_new := regexp_replace(v_old, 'console\.config_history\y', 'config.audit', 'g');
        v_new := regexp_replace(
            v_new,
            'console\.(projects|schemas|tables|rls|catalog|config|sync_config|export_config|import_config|import_preview|import_schemas|rules|replace_rls|scopes|mine_table|record_change|stamp|require_claim|keep_claim|name_schema|keep_name|order_rls|enqueue_once|keep_history|refuse_truncate)\y',
            'config.\1',
            'g'
        );
        EXECUTE v_new;
    END LOOP;

    IF EXISTS (
        SELECT 1
        FROM pg_catalog.pg_proc AS p
        INNER JOIN pg_catalog.pg_namespace AS n ON p.pronamespace = n.oid
        WHERE
            n.nspname IN ('console', 'config', 'data_proxy', 'rbac', 'access')
            AND p.prokind IN ('f', 'p')
            AND p.prosrc ~ 'console\.(projects|schemas|tables|rls|catalog|config_history|config|sync_config|export_config|import_config|import_preview|import_schemas|rules|replace_rls|scopes|mine_table|record_change|stamp|require_claim|keep_claim|name_schema|keep_name|order_rls|enqueue_once|keep_history|refuse_truncate)\y'
    ) THEN
        RAISE EXCEPTION 'A function still names an object that moved to the schema config';
    END IF;

    -- The preview lists schemas, tables and rules, so it leaves out the new rows of the projects.
    v_old := pg_catalog.pg_get_functiondef('config.import_preview(jsonb)'::regprocedure);
    v_new := replace(v_old, 'WHERE c.object <> ''rls''', 'WHERE c.object NOT IN (''rls'', ''projects'')');
    IF v_new = v_old THEN
        RAISE EXCEPTION 'The import preview does not have the filter that the migration changes';
    END IF;
    EXECUTE v_new;
END
$rewrite$;
-- +goose StatementEnd

-- The audit of a project has an empty schema name, and its key is the name of the project.
-- The record_change function keeps the body that the rewrite made, plus one branch for projects.
-- +goose StatementBegin
DO $audit$
DECLARE
    v_old text := pg_catalog.pg_get_functiondef('config.record_change()'::regprocedure);
    v_new text;
BEGIN
    v_new := replace(
        v_old,
        'WHEN ''schemas'' THEN changed ->> ''name''',
        'WHEN ''projects'' THEN '''' WHEN ''schemas'' THEN changed ->> ''name'''
    );
    IF v_new = v_old THEN
        RAISE EXCEPTION 'The function record_change does not have the branch that the migration extends';
    END IF;
    EXECUTE v_new;
END
$audit$;
-- +goose StatementEnd

CREATE TRIGGER record_change
AFTER INSERT OR UPDATE OR DELETE ON config.projects
FOR EACH ROW EXECUTE FUNCTION config.record_change();

DROP POLICY read_scope ON config.audit;
CREATE POLICY read_scope ON config.audit FOR SELECT
USING (
    rbac.can('read_config')
    AND CASE WHEN object = 'projects' THEN rbac.mine(NULL, key) ELSE rbac.mine(schema_name) END
);

-- noqa: disable=RF05
-- +goose ENVSUB ON
GRANT USAGE ON SCHEMA config TO "${AUTH_ANON_ROLE}";
GRANT USAGE ON SCHEMA config TO "${AUTH_USER_ROLE}";

ALTER DEFAULT PRIVILEGES FOR ROLE "${PGUSER}" IN SCHEMA config
GRANT SELECT ON TABLES TO "${AUTH_USER_ROLE}";

ALTER DEFAULT PRIVILEGES FOR ROLE "${PGUSER}" IN SCHEMA config
GRANT EXECUTE ON FUNCTIONS TO "${AUTH_USER_ROLE}";
-- +goose ENVSUB OFF

-- +goose Down
-- noqa: disable=PRS,CP02,LT05
-- +goose ENVSUB ON
ALTER DEFAULT PRIVILEGES FOR ROLE "${PGUSER}" IN SCHEMA config
REVOKE EXECUTE ON FUNCTIONS FROM "${AUTH_USER_ROLE}";

ALTER DEFAULT PRIVILEGES FOR ROLE "${PGUSER}" IN SCHEMA config
REVOKE SELECT ON TABLES FROM "${AUTH_USER_ROLE}";

REVOKE USAGE ON SCHEMA config FROM "${AUTH_USER_ROLE}";
REVOKE USAGE ON SCHEMA config FROM "${AUTH_ANON_ROLE}";
-- +goose ENVSUB OFF

DROP POLICY read_scope ON config.audit;
CREATE POLICY read_scope ON config.audit FOR SELECT
USING (rbac.can('read_config') AND rbac.mine(schema_name));

DROP TRIGGER record_change ON config.projects;

ALTER FUNCTION config.config() SET SCHEMA console;
ALTER FUNCTION config.sync_config() SET SCHEMA console;
ALTER FUNCTION config.export_config() SET SCHEMA console;
ALTER FUNCTION config.import_config(jsonb) SET SCHEMA console;
ALTER FUNCTION config.import_preview(jsonb) SET SCHEMA console;
ALTER FUNCTION config.import_schemas(jsonb) SET SCHEMA console;
ALTER FUNCTION config.rules() SET SCHEMA console;
ALTER FUNCTION config.replace_rls(text, jsonb) SET SCHEMA console;
ALTER FUNCTION config.scopes() SET SCHEMA console;
ALTER FUNCTION config.mine_table(text) SET SCHEMA console;
ALTER FUNCTION config.record_change() SET SCHEMA console;
ALTER FUNCTION config.stamp() SET SCHEMA console;
ALTER FUNCTION config.require_claim() SET SCHEMA console;
ALTER FUNCTION config.keep_claim() SET SCHEMA console;
ALTER FUNCTION config.name_schema() SET SCHEMA console;
ALTER FUNCTION config.keep_name() SET SCHEMA console;
ALTER FUNCTION config.order_rls() SET SCHEMA console;
ALTER FUNCTION config.enqueue_once() SET SCHEMA console;
ALTER FUNCTION config.keep_history() SET SCHEMA console;
ALTER FUNCTION config.refuse_truncate() SET SCHEMA console;

ALTER TABLE config.audit RENAME CONSTRAINT audit_action_check TO config_history_action_check;
ALTER TABLE config.audit RENAME CONSTRAINT audit_object_check TO config_history_object_check;
ALTER INDEX config.audit_by_time RENAME TO config_history_by_time;
ALTER INDEX config.audit_pkey RENAME TO config_history_pkey;
ALTER SEQUENCE config.audit_id_seq RENAME TO config_history_id_seq;
ALTER TABLE config.audit RENAME TO config_history;

ALTER VIEW config.catalog SET SCHEMA console;
ALTER TABLE config.config_history SET SCHEMA console;
ALTER TABLE config.rls SET SCHEMA console;
ALTER TABLE config.tables SET SCHEMA console;
ALTER TABLE config.schemas SET SCHEMA console;
ALTER TABLE config.projects SET SCHEMA console;

-- +goose StatementBegin
DO $rewrite$
DECLARE
    v_function record;
    v_new text;
BEGIN
    FOR v_function IN
        SELECT p.oid
        FROM pg_catalog.pg_proc AS p
        INNER JOIN pg_catalog.pg_namespace AS n ON p.pronamespace = n.oid
        WHERE
            n.nspname IN ('console', 'data_proxy', 'rbac', 'access')
            AND p.prokind IN ('f', 'p')
            AND p.prosrc ~ '\yconfig\.(projects|schemas|tables|rls|catalog|audit|config|sync_config|export_config|import_config|import_preview|import_schemas|rules|replace_rls|scopes|mine_table|record_change|stamp|require_claim|keep_claim|name_schema|keep_name|order_rls|enqueue_once|keep_history|refuse_truncate)\y'
    LOOP
        v_new := regexp_replace(pg_catalog.pg_get_functiondef(v_function.oid), '\yconfig\.audit\y', 'console.config_history', 'g');
        v_new := regexp_replace(
            v_new,
            '\yconfig\.(projects|schemas|tables|rls|catalog|config|sync_config|export_config|import_config|import_preview|import_schemas|rules|replace_rls|scopes|mine_table|record_change|stamp|require_claim|keep_claim|name_schema|keep_name|order_rls|enqueue_once|keep_history|refuse_truncate)\y',
            'console.\1',
            'g'
        );
        EXECUTE v_new;
    END LOOP;

    -- The first release had no audit of the projects, so the preview needs no filter for them.
    v_new := pg_catalog.pg_get_functiondef('console.import_preview(jsonb)'::regprocedure);
    v_new := replace(v_new, 'WHERE c.object NOT IN (''rls'', ''projects'')', 'WHERE c.object <> ''rls''');
    EXECUTE v_new;
END
$rewrite$;
-- +goose StatementEnd

DROP SCHEMA config;
