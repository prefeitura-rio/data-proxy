-- +goose Up
-- Record project changes and protect configuration and grant history from direct
-- mutation or truncation. Refuse rollback when project audit history exists.

-- noqa: disable=CP02,LT05

ALTER FUNCTION console.record_change() SET SCHEMA config;
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION config.record_change()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
DECLARE
    old_json jsonb := CASE WHEN TG_OP <> 'INSERT' THEN to_jsonb(OLD) - 'rule_group' - 'sort_order' END;
    new_json jsonb := CASE WHEN TG_OP <> 'DELETE' THEN to_jsonb(NEW) - 'rule_group' - 'sort_order' END;
    changed jsonb := coalesce(new_json, old_json);
    in_schema text;
BEGIN
    in_schema := CASE TG_TABLE_NAME
        WHEN 'projects' THEN ''
        WHEN 'schemas' THEN changed ->> 'name'
        WHEN 'tables' THEN changed ->> 'schema'
        ELSE (
            SELECT t.schema FROM config.tables AS t WHERE t.name = changed ->> 'table_name'
        )
    END;

    IF in_schema IS NULL THEN
        RETURN NULL;
    END IF;

    INSERT INTO config.audit (
        changed_by, action, object, schema_name, key, old_row, new_row
    )
    VALUES (
        data_proxy.username(),
        lower(TG_OP),
        TG_TABLE_NAME,
        in_schema,
        coalesce(changed ->> 'name', (changed ->> 'table_name') || '.' || (changed ->> 'column_name')),
        old_json,
        new_json
    );

    RETURN NULL;
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION config.keep_history()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    RAISE EXCEPTION 'The configuration history only grows' USING ERRCODE = 'insufficient_privilege';
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION config.refuse_truncate()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    RAISE EXCEPTION '% only grows', TG_TABLE_NAME USING ERRCODE = 'insufficient_privilege';
END
$$;
-- +goose StatementEnd

CREATE TRIGGER record_change AFTER INSERT OR UPDATE OR DELETE ON config.projects
FOR EACH ROW EXECUTE FUNCTION config.record_change();
CREATE TRIGGER keep_history BEFORE UPDATE OR DELETE ON config.audit
FOR EACH ROW EXECUTE FUNCTION config.keep_history();
CREATE TRIGGER keep_history_on_truncate BEFORE TRUNCATE ON config.audit
FOR EACH STATEMENT EXECUTE FUNCTION config.refuse_truncate();
CREATE TRIGGER keep_log_on_truncate BEFORE TRUNCATE ON access.log FOR EACH STATEMENT EXECUTE FUNCTION config.refuse_truncate();
ALTER TABLE config.audit DROP CONSTRAINT audit_object_check;
ALTER TABLE config.audit ADD CONSTRAINT audit_object_check CHECK (object IN ('projects', 'schemas', 'tables', 'rls'));
DROP POLICY read_scope ON config.audit;
CREATE POLICY read_scope ON config.audit FOR SELECT USING (
    rbac.can('read_config') AND CASE WHEN object = 'projects' THEN rbac.mine(NULL, key) ELSE rbac.mine(schema_name) END
);
-- noqa: disable=RF05
-- +goose ENVSUB ON
REVOKE ALL ON FUNCTION config.keep_history() FROM PUBLIC, "${AUTH_USER_ROLE}", "${AUTH_ANON_ROLE}";
GRANT EXECUTE ON FUNCTION config.keep_history() TO "${AUTH_USER_ROLE}";

REVOKE ALL ON FUNCTION config.refuse_truncate() FROM PUBLIC, "${AUTH_USER_ROLE}", "${AUTH_ANON_ROLE}";
GRANT EXECUTE ON FUNCTION config.refuse_truncate() TO "${AUTH_USER_ROLE}";

-- +goose ENVSUB OFF
-- noqa: enable=RF05

-- +goose Down
-- +goose StatementBegin
DO $$
BEGIN
    IF EXISTS (SELECT FROM config.audit WHERE object='projects') THEN
        RAISE EXCEPTION 'Project audit history prevents rollback to version 18' USING ERRCODE='check_violation';
    END IF;
END
$$;
-- +goose StatementEnd

DROP TRIGGER record_change ON config.projects;
DROP TRIGGER keep_history ON config.audit;
DROP TRIGGER keep_history_on_truncate ON config.audit;
DROP TRIGGER keep_log_on_truncate ON access.log;
ALTER TABLE config.audit DROP CONSTRAINT audit_object_check;
ALTER TABLE config.audit ADD CONSTRAINT audit_object_check CHECK (object IN ('schemas', 'tables', 'rls'));
ALTER POLICY read_scope ON config.audit USING (rbac.can('read_config') AND rbac.mine(schema_name));

DROP FUNCTION config.keep_history();
DROP FUNCTION config.refuse_truncate();
ALTER FUNCTION config.record_change() SET SCHEMA console;

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION console.record_change()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
DECLARE
    old_json jsonb := CASE WHEN TG_OP <> 'INSERT' THEN to_jsonb(OLD) - 'rule_group' - 'sort_order' END;
    new_json jsonb := CASE WHEN TG_OP <> 'DELETE' THEN to_jsonb(NEW) - 'rule_group' - 'sort_order' END;
    changed jsonb := coalesce(new_json, old_json);
    in_schema text;
BEGIN
    in_schema := CASE TG_TABLE_NAME
        WHEN 'schemas' THEN changed ->> 'name'
        WHEN 'tables' THEN changed ->> 'schema'
        ELSE (
            SELECT t.schema FROM console.tables AS t WHERE t.name = changed ->> 'table_name'
        )
    END;

    IF in_schema IS NULL THEN
        RETURN NULL;
    END IF;

    INSERT INTO console.config_history (
        changed_by, action, object, schema_name, key, old_row, new_row
    )
    VALUES (
        console.username(),
        lower(TG_OP),
        TG_TABLE_NAME,
        in_schema,
        coalesce(changed ->> 'name', (changed ->> 'table_name') || '.' || (changed ->> 'column_name')),
        old_json,
        new_json
    );

    RETURN NULL;
END
$$;
-- +goose StatementEnd
