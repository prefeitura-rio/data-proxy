-- +goose Up
-- Keep claim names compatible with settings, reserve config as a project name and
-- prevent deletion of the default project. Unit types remain non-empty data labels.

-- noqa: disable=LT05

-- +goose StatementBegin
DO $check$
BEGIN
    IF EXISTS (SELECT FROM config.projects WHERE name = 'config') THEN
        RAISE EXCEPTION 'The project name config is reserved'
            USING ERRCODE = 'check_violation',
                HINT = 'Stop the deployment and resolve the project name conflict before retrying. See docs/using.md.';
    END IF;
END
$check$;
-- +goose StatementEnd

ALTER TABLE config.projects
ADD CONSTRAINT projects_reserved_name CHECK (name <> 'config');

ALTER TABLE config.rls DROP CONSTRAINT rls_unit_type_name;

ALTER POLICY delete_scope ON config.projects USING (rbac.can('delete_config') AND name <> 'default' AND rbac.mine(NULL, name));

-- +goose Down
ALTER TABLE config.projects DROP CONSTRAINT projects_reserved_name;
ALTER TABLE config.rls
ADD CONSTRAINT rls_unit_type_name CHECK (unit_type ~ '^[A-Za-z_][A-Za-z0-9_]*$');
ALTER POLICY delete_scope ON config.projects USING (rbac.can('delete_config') AND rbac.mine(NULL, name));
