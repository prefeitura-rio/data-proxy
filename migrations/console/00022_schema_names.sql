-- +goose Up
-- Rename physical schemas and recorded references to project__schema while preserving
-- existing S3 prefixes. Reconcile schedules and queue a serving rebuild.

-- noqa: disable=CP02,LT05

CREATE UNIQUE INDEX schemas_data_prefix ON config.schemas (
    (
        CASE
            WHEN project = 'default' THEN short_name
            ELSE project || '_' || short_name
        END
    )
);
ALTER FUNCTION console.name_schema() SET SCHEMA config;
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION config.name_schema()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF new.name IS NULL THEN
        IF new.short_name IS NULL THEN
            RAISE EXCEPTION 'A schema needs a name, or a project and a short name'
                USING ERRCODE = 'check_violation';
        END IF;
        new.name := new.project || '__' || new.short_name;
    ELSIF new.short_name IS NULL AND starts_with(new.name, new.project || '__') THEN
        new.short_name := substr(new.name, length(new.project) + 3);
    END IF;
    RETURN new;
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.rename_schemas(p_forward boolean)
RETURNS void
LANGUAGE plpgsql
AS $$
DECLARE
    v_schema record;
BEGIN
    ALTER TABLE config.schemas DISABLE TRIGGER USER;
    ALTER TABLE config.tables DISABLE TRIGGER USER;
    ALTER TABLE config.schemas DROP CONSTRAINT schemas_name_parts;

    FOR v_schema IN
        SELECT
            s.name AS old,
            CASE WHEN p_forward THEN s.project || '__' || s.short_name
                WHEN s.project = 'default' THEN s.short_name
                ELSE s.project || '_' || s.short_name
            END AS new
        FROM config.schemas AS s
    LOOP
        CONTINUE WHEN v_schema.old = v_schema.new;
        UPDATE config.schemas SET name = v_schema.new WHERE name = v_schema.old;
        UPDATE config.audit SET schema_name = v_schema.new WHERE schema_name = v_schema.old;
        UPDATE config.audit SET key = v_schema.new WHERE object = 'schemas' AND key = v_schema.old;
        UPDATE data_proxy.scope SET schema_name = v_schema.new WHERE schema_name = v_schema.old;
        UPDATE data_proxy.state
        SET table_name = v_schema.new || substr(table_name, length(v_schema.old) + 1)
        WHERE split_part(table_name, '.', 1) = v_schema.old AND strpos(table_name, '.') > 0;
        UPDATE data_proxy.errors
        SET fields = jsonb_set(fields, '{schema}', to_jsonb(v_schema.new))
        WHERE fields ->> 'schema' = v_schema.old;
        UPDATE data_proxy.errors
        SET fields = jsonb_set(
            fields, '{table}', to_jsonb(v_schema.new || substr(fields ->> 'table', length(v_schema.old) + 1))
        )
        WHERE split_part(fields ->> 'table', '.', 1) = v_schema.old AND strpos(fields ->> 'table', '.') > 0;
        DELETE FROM dbos.workflow_schedules WHERE schedule_name = 'sync-' || v_schema.old;

        IF to_regnamespace(quote_ident(v_schema.old)) IS NOT NULL
            AND to_regnamespace(quote_ident(v_schema.new)) IS NULL THEN
            EXECUTE format('ALTER SCHEMA %I RENAME TO %I', v_schema.old, v_schema.new);
        END IF;
    END LOOP;

    IF p_forward THEN
        ALTER TABLE config.schemas ADD CONSTRAINT schemas_name_parts
        CHECK (name = project || '__' || short_name);
    ELSE
        ALTER TABLE config.schemas ADD CONSTRAINT schemas_name_parts CHECK (
            name = CASE WHEN project = 'default' THEN short_name ELSE project || '_' || short_name END
        );
    END IF;

    ALTER TABLE config.tables ENABLE TRIGGER USER;
    ALTER TABLE config.schemas ENABLE TRIGGER USER;
END
$$;
-- +goose StatementEnd

SELECT data_proxy.rename_schemas(TRUE);

-- +goose StatementBegin
DO $enqueue$
BEGIN
    IF EXISTS (SELECT FROM config.schemas) THEN
        PERFORM dbos.enqueue_workflow(
            workflow_name => 'reconcile_schedules', queue_name => 'schedules'
        );
        PERFORM dbos.enqueue_workflow(
            workflow_name => 'run_sync',
            queue_name => 'sync',
            positional_args => ARRAY[
                to_json(now()),
                json_build_object(
                    'schemas', (SELECT array_agg(name ORDER BY name) FROM config.schemas),
                    'tables', ARRAY[]::text[]
                )
            ]
        );
    END IF;
END
$enqueue$;

-- +goose StatementEnd

-- noqa: disable=RF05
-- +goose ENVSUB ON
REVOKE ALL ON FUNCTION data_proxy.rename_schemas(p_forward boolean) FROM PUBLIC, "${AUTH_USER_ROLE}", "${AUTH_ANON_ROLE}";

-- +goose ENVSUB OFF
-- noqa: enable=RF05

-- +goose Down
SELECT data_proxy.rename_schemas(FALSE);
DROP INDEX config.schemas_data_prefix;
DROP FUNCTION data_proxy.rename_schemas(p_forward boolean);
ALTER FUNCTION config.name_schema() SET SCHEMA console;

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION console.name_schema()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF new.name IS NULL THEN
        IF new.short_name IS NULL THEN
            RAISE EXCEPTION 'A schema needs a name, or a project and a short name'
                USING ERRCODE = 'check_violation';
        END IF;
        new.name := CASE
            WHEN new.project = 'default' THEN new.short_name
            ELSE new.project || '_' || new.short_name
        END;
    ELSIF new.short_name IS NULL THEN
        new.short_name := CASE
            WHEN new.project = 'default' THEN new.name
            WHEN starts_with(new.name, new.project || '_') THEN substr(new.name, length(new.project) + 2)
        END;
    END IF;
    RETURN new;
END
$$;
-- +goose StatementEnd
