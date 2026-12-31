-- +goose Up
-- Move sync scope and error tables beside their readers.
-- Update stored function bodies to the renamed tables.

-- The same release updates callers while PostgreSQL preserves table identity.
-- squawk-ignore prefer-robust-stmts,renaming-table
ALTER TABLE data_proxy.errors RENAME TO error_log;

ALTER SEQUENCE data_proxy.errors_id_seq
    -- The same release updates callers while PostgreSQL preserves object identity.
    -- squawk-ignore renaming-object
    RENAME TO error_log_id_seq;

ALTER INDEX data_proxy.errors_pkey
-- The same release updates callers while PostgreSQL preserves object identity.
-- squawk-ignore renaming-object
RENAME TO error_log_pkey;

ALTER INDEX data_proxy.errors_by_time
-- The same release updates callers while PostgreSQL preserves object identity.
-- squawk-ignore renaming-object
RENAME TO error_log_by_time;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema,prefer-robust-stmts
ALTER TABLE data_proxy.scope SET SCHEMA syncs;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema,prefer-robust-stmts
ALTER TABLE data_proxy.error_log SET SCHEMA syncs;

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION syncs.sees(workflow text, partition_key text)
    RETURNS boolean
    LANGUAGE plpgsql
    STABLE
    SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $function$
BEGIN
    RETURN rbac.mine(partition_key)
        OR EXISTS(
            SELECT
            FROM
                syncs.scope AS s
            WHERE
                s.workflow_id = workflow
                AND rbac.mine(s.schema_name));
END
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION syncs.start_sync(
    schemas text[] DEFAULT '{}'::text[], tables text[] DEFAULT '{}'::text[]
)
    RETURNS text
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $function$
DECLARE
    scope text[] := syncs.start_scope(schemas, tables);
    unknown text[];
    pending text[];
    run text;
BEGIN
    SELECT
        array_agg(s.name ORDER BY s.name)
    INTO
        unknown
    FROM
        unnest(scope) AS s(name)
    LEFT JOIN config.schemas AS c ON s.name = c.name
WHERE
    c.name IS NULL;

    IF unknown IS NOT NULL THEN
        RAISE EXCEPTION 'Unknown schemas: %', array_to_string(unknown, ', ')
            USING ERRCODE = 'PT400';
    END IF;

    SELECT
        array_agg(s.name ORDER BY s.name)
    INTO
        pending
    FROM
        unnest(scope) AS s(name)
WHERE
    to_regnamespace(quote_ident(s.name)) IS NULL;

    IF pending IS NOT NULL THEN
        RAISE EXCEPTION 'Schemas not provisioned yet: %', array_to_string(pending, ', ')
            USING ERRCODE = 'PT409';
    END IF;

    run := dbos.enqueue_workflow(workflow_name => 'run_sync', queue_name => 'sync', positional_args => ARRAY[to_json(now()), json_build_object('schemas', scope, 'tables', tables)], authenticated_user => syncs.username());

    INSERT INTO syncs.scope(workflow_id, run_id, schema_name)
    SELECT
        run,
        run,
        s.name
    FROM
        unnest(scope) AS s(name)
ON CONFLICT
    DO NOTHING;

    RETURN run;
END
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION syncs.retry_run(run text)
    RETURNS text
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $function$
DECLARE
    scope text[];
BEGIN
    PERFORM
        syncs.guard_run(run, ARRAY['SUCCESS', 'ERROR', 'CANCELLED', 'MAX_RECOVERY_ATTEMPTS_EXCEEDED']);

    scope := ARRAY ( SELECT DISTINCT
            s.schema_name
        FROM
            syncs.scope AS s
        WHERE
            s.run_id = run
            AND rbac.mine(s.schema_name)
        ORDER BY
            s.schema_name);

    IF cardinality(scope) = 0 THEN
        RAISE EXCEPTION 'The run has no schema that the token reaches'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    RETURN syncs.start_sync(scope, '{}');
END
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION schemas.rename(p_forward boolean)
    RETURNS void
    LANGUAGE plpgsql
    AS $function$
DECLARE
    v_schema record;
BEGIN
    ALTER TABLE config.schemas DISABLE TRIGGER USER;
    ALTER TABLE config.tables DISABLE TRIGGER USER;
    ALTER TABLE config.audit DISABLE TRIGGER keep_history;
    ALTER TABLE config.schemas
        DROP CONSTRAINT schemas_name_parts;

    FOR v_schema IN
    SELECT
        s.name AS old,
        CASE WHEN p_forward THEN
            s.project || '__' || s.short_name
        WHEN s.project = 'default' THEN
            s.short_name
        ELSE
            s.project || '_' || s.short_name
        END AS new
    FROM
        config.schemas AS s LOOP
            CONTINUE
            WHEN v_schema.old = v_schema.new;
            UPDATE
                config.schemas
            SET
                name = v_schema.new
            WHERE
                name = v_schema.old;
            UPDATE
                config.audit
            SET
                schema_name = v_schema.new
            WHERE
                schema_name = v_schema.old;
            UPDATE
                config.audit
            SET
                key = v_schema.new
            WHERE
                object = 'schemas'
                AND key = v_schema.old;
            UPDATE
                syncs.scope
            SET
                schema_name = v_schema.new
            WHERE
                schema_name = v_schema.old;
            UPDATE
                data_proxy.state
            SET
                table_name = v_schema.new || substr(table_name, length(v_schema.old) + 1)
            WHERE
                split_part(table_name, '.', 1) = v_schema.old
                AND strpos(table_name, '.') > 0;
            UPDATE
                syncs.error_log
            SET
                fields = jsonb_set(fields, '{schema}', to_jsonb(v_schema.new))
            WHERE
                fields ->> 'schema' = v_schema.old;
            UPDATE
                syncs.error_log
            SET
                fields = jsonb_set(fields, '{table}', to_jsonb(v_schema.new || substr(fields ->> 'table', length(v_schema.old) + 1)))
            WHERE
                split_part(fields ->> 'table', '.', 1) = v_schema.old
                AND strpos(fields ->> 'table', '.') > 0;
            DELETE FROM dbos.workflow_schedules
            WHERE schedule_name = 'sync-' || v_schema.old;

            IF to_regnamespace(quote_ident(v_schema.old)) IS NOT NULL AND to_regnamespace(quote_ident(v_schema.new)) IS NULL THEN
                EXECUTE format('ALTER SCHEMA %I RENAME TO %I', v_schema.old, v_schema.new);
            END IF;
        END LOOP;

    IF p_forward THEN
        ALTER TABLE config.schemas
            ADD CONSTRAINT schemas_name_parts CHECK (name = project || '__' || short_name);
    ELSE
        ALTER TABLE config.schemas
            ADD CONSTRAINT schemas_name_parts CHECK (name = CASE WHEN project = 'default' THEN
                short_name
            ELSE
                project || '_' || short_name
            END);
    END IF;

    ALTER TABLE config.audit ENABLE TRIGGER keep_history;
    ALTER TABLE config.tables ENABLE TRIGGER USER;
    ALTER TABLE config.schemas ENABLE TRIGGER USER;
END
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE PROCEDURE data_proxy.prune_workflows(IN p_retention interval)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'dbos', 'pg_temp'
AS $procedure$
DECLARE
    pruned_count integer;
BEGIN
    DELETE FROM dbos.workflow_status AS workflow
    WHERE workflow.status IN ('SUCCESS', 'ERROR', 'CANCELLED', 'MAX_RECOVERY_ATTEMPTS_EXCEEDED')
        AND workflow.updated_at <(EXTRACT(epoch FROM clock_timestamp() - p_retention) * 1000)::bigint;

    GET DIAGNOSTICS pruned_count = ROW_COUNT;

    DELETE FROM syncs.error_log
    WHERE recorded_at < clock_timestamp() - p_retention;

    DELETE FROM syncs.scope AS scope
    WHERE NOT EXISTS (
            SELECT
                1
            FROM
                dbos.workflow_status AS workflow
            WHERE
                workflow.workflow_uuid = scope.workflow_id);

    RAISE NOTICE 'Pruned % DBOS workflows', pruned_count;
END;
$procedure$;

-- +goose StatementEnd
-- +goose Down

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema,prefer-robust-stmts
ALTER TABLE syncs.error_log SET SCHEMA data_proxy;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema,prefer-robust-stmts
ALTER TABLE syncs.scope SET SCHEMA data_proxy;

ALTER INDEX data_proxy.error_log_by_time
-- The same release updates callers while PostgreSQL preserves object identity.
-- squawk-ignore renaming-object
RENAME TO errors_by_time;

ALTER INDEX data_proxy.error_log_pkey
-- The same release updates callers while PostgreSQL preserves object identity.
-- squawk-ignore renaming-object
RENAME TO errors_pkey;

ALTER SEQUENCE data_proxy.error_log_id_seq
    -- The same release updates callers while PostgreSQL preserves object identity.
    -- squawk-ignore renaming-object
    RENAME TO errors_id_seq;

-- The same release updates callers while PostgreSQL preserves table identity.
-- squawk-ignore prefer-robust-stmts,renaming-table
ALTER TABLE data_proxy.error_log RENAME TO errors;

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION syncs.sees(workflow text, partition_key text)
    RETURNS boolean
    LANGUAGE plpgsql
    STABLE
    SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $function$
BEGIN
    RETURN rbac.mine(partition_key)
        OR EXISTS(
            SELECT
            FROM
                data_proxy.scope AS s
            WHERE
                s.workflow_id = workflow
                AND rbac.mine(s.schema_name));
END
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION syncs.start_sync(
    schemas text[] DEFAULT '{}'::text[], tables text[] DEFAULT '{}'::text[]
)
    RETURNS text
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $function$
DECLARE
    scope text[] := syncs.start_scope(schemas, tables);
    unknown text[];
    pending text[];
    run text;
BEGIN
    SELECT
        array_agg(s.name ORDER BY s.name)
    INTO
        unknown
    FROM
        unnest(scope) AS s(name)
    LEFT JOIN config.schemas AS c ON s.name = c.name
WHERE
    c.name IS NULL;

    IF unknown IS NOT NULL THEN
        RAISE EXCEPTION 'Unknown schemas: %', array_to_string(unknown, ', ')
            USING ERRCODE = 'PT400';
    END IF;

    SELECT
        array_agg(s.name ORDER BY s.name)
    INTO
        pending
    FROM
        unnest(scope) AS s(name)
WHERE
    to_regnamespace(quote_ident(s.name)) IS NULL;

    IF pending IS NOT NULL THEN
        RAISE EXCEPTION 'Schemas not provisioned yet: %', array_to_string(pending, ', ')
            USING ERRCODE = 'PT409';
    END IF;

    run := dbos.enqueue_workflow(workflow_name => 'run_sync', queue_name => 'sync', positional_args => ARRAY[to_json(now()), json_build_object('schemas', scope, 'tables', tables)], authenticated_user => syncs.username());

    INSERT INTO data_proxy.scope(workflow_id, run_id, schema_name)
    SELECT
        run,
        run,
        s.name
    FROM
        unnest(scope) AS s(name)
ON CONFLICT
    DO NOTHING;

    RETURN run;
END
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION syncs.retry_run(run text)
    RETURNS text
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $function$
DECLARE
    scope text[];
BEGIN
    PERFORM
        syncs.guard_run(run, ARRAY['SUCCESS', 'ERROR', 'CANCELLED', 'MAX_RECOVERY_ATTEMPTS_EXCEEDED']);

    scope := ARRAY ( SELECT DISTINCT
            s.schema_name
        FROM
            data_proxy.scope AS s
        WHERE
            s.run_id = run
            AND rbac.mine(s.schema_name)
        ORDER BY
            s.schema_name);

    IF cardinality(scope) = 0 THEN
        RAISE EXCEPTION 'The run has no schema that the token reaches'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    RETURN syncs.start_sync(scope, '{}');
END
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION schemas.rename(p_forward boolean)
    RETURNS void
    LANGUAGE plpgsql
    AS $function$
DECLARE
    v_schema record;
BEGIN
    ALTER TABLE config.schemas DISABLE TRIGGER USER;
    ALTER TABLE config.tables DISABLE TRIGGER USER;
    ALTER TABLE config.schemas
        DROP CONSTRAINT schemas_name_parts;

    FOR v_schema IN
    SELECT
        s.name AS old,
        CASE WHEN p_forward THEN
            s.project || '__' || s.short_name
        WHEN s.project = 'default' THEN
            s.short_name
        ELSE
            s.project || '_' || s.short_name
        END AS new
    FROM
        config.schemas AS s LOOP
            CONTINUE
            WHEN v_schema.old = v_schema.new;
            UPDATE
                config.schemas
            SET
                name = v_schema.new
            WHERE
                name = v_schema.old;
            UPDATE
                config.audit
            SET
                schema_name = v_schema.new
            WHERE
                schema_name = v_schema.old;
            UPDATE
                config.audit
            SET
                key = v_schema.new
            WHERE
                object = 'schemas'
                AND key = v_schema.old;
            UPDATE
                data_proxy.scope
            SET
                schema_name = v_schema.new
            WHERE
                schema_name = v_schema.old;
            UPDATE
                data_proxy.state
            SET
                table_name = v_schema.new || substr(table_name, length(v_schema.old) + 1)
            WHERE
                split_part(table_name, '.', 1) = v_schema.old
                AND strpos(table_name, '.') > 0;
            UPDATE
                data_proxy.errors
            SET
                fields = jsonb_set(fields, '{schema}', to_jsonb(v_schema.new))
            WHERE
                fields ->> 'schema' = v_schema.old;
            UPDATE
                data_proxy.errors
            SET
                fields = jsonb_set(fields, '{table}', to_jsonb(v_schema.new || substr(fields ->> 'table', length(v_schema.old) + 1)))
            WHERE
                split_part(fields ->> 'table', '.', 1) = v_schema.old
                AND strpos(fields ->> 'table', '.') > 0;
            DELETE FROM dbos.workflow_schedules
            WHERE schedule_name = 'sync-' || v_schema.old;

            IF to_regnamespace(quote_ident(v_schema.old)) IS NOT NULL AND to_regnamespace(quote_ident(v_schema.new)) IS NULL THEN
                EXECUTE format('ALTER SCHEMA %I RENAME TO %I', v_schema.old, v_schema.new);
            END IF;
        END LOOP;

    IF p_forward THEN
        ALTER TABLE config.schemas
            ADD CONSTRAINT schemas_name_parts CHECK (name = project || '__' || short_name);
    ELSE
        ALTER TABLE config.schemas
            ADD CONSTRAINT schemas_name_parts CHECK (name = CASE WHEN project = 'default' THEN
                short_name
            ELSE
                project || '_' || short_name
            END);
    END IF;

    ALTER TABLE config.tables ENABLE TRIGGER USER;
    ALTER TABLE config.schemas ENABLE TRIGGER USER;
END
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE PROCEDURE data_proxy.prune_workflows(IN p_retention interval)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'dbos', 'pg_temp'
AS $procedure$
DECLARE
    pruned_count integer;
BEGIN
    DELETE FROM dbos.workflow_status AS workflow
    WHERE workflow.status IN ('SUCCESS', 'ERROR', 'CANCELLED', 'MAX_RECOVERY_ATTEMPTS_EXCEEDED')
        AND workflow.updated_at <(EXTRACT(epoch FROM clock_timestamp() - p_retention) * 1000)::bigint;

    GET DIAGNOSTICS pruned_count = ROW_COUNT;

    DELETE FROM data_proxy.errors
    WHERE recorded_at < clock_timestamp() - p_retention;

    DELETE FROM data_proxy.scope AS scope
    WHERE NOT EXISTS (
            SELECT
                1
            FROM
                dbos.workflow_status AS workflow
            WHERE
                workflow.workflow_uuid = scope.workflow_id);

    RAISE NOTICE 'Pruned % DBOS workflows', pruned_count;
END;
$procedure$;

-- +goose StatementEnd
