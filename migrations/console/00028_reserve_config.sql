-- +goose Up
-- noqa: disable=PRS,CP02
-- Reserves config as a project name because the proxy uses it for the configuration
-- profile. An existing project needs operator intervention before the upgrade. The
-- migration never renames a project or deletes its configuration or data.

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

-- +goose Down
-- noqa: disable=PRS,CP02
ALTER TABLE config.projects DROP CONSTRAINT projects_reserved_name;
