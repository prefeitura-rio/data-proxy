-- +goose Up
-- Move sync control helpers beside the history and schedules they manage.

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION data_proxy.start_sync(schemas text[], tables text[]) SET SCHEMA syncs;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION data_proxy.start_scope(schemas text[], tables text[]) SET SCHEMA syncs;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION data_proxy.retry_run(run text) SET SCHEMA syncs;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION data_proxy.control_run(action text, run text) SET SCHEMA syncs;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION data_proxy.guard_run(run text, allowed text[]) SET SCHEMA syncs;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION data_proxy.guard_schedule(target text) SET SCHEMA syncs;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION data_proxy.control_schedule(action text, target text) SET SCHEMA syncs;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION data_proxy.set_schedule(schedule_name text, cron text) SET SCHEMA syncs;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION data_proxy.schedule_schema(schedule_name text) SET SCHEMA syncs;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION data_proxy.sees(workflow text, partition_key text) SET SCHEMA syncs;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION data_proxy.username() SET SCHEMA syncs;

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
CREATE OR REPLACE FUNCTION syncs.start_scope(
    schemas text[] DEFAULT '{}'::text[], tables text[] DEFAULT '{}'::text[]
)
    RETURNS text[]
    LANGUAGE plpgsql
    STABLE
    SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $function$
DECLARE
    scope text[] := schemas;
BEGIN
    IF NOT rbac.can('start_sync') THEN
        RAISE EXCEPTION 'The token lacks the start_sync permission'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    IF cardinality(scope) = 0 AND cardinality(tables) > 0 THEN
        scope := ARRAY ( SELECT DISTINCT
                t.schema
            FROM
                config.tables AS t
            WHERE
                t.name = ANY (tables));
    ELSIF cardinality(scope) = 0 THEN
        scope := ARRAY (
            SELECT
                s.name
            FROM
                config.schemas AS s
            WHERE
                rbac.mine(s.name)
            ORDER BY
                s.name);
    END IF;

    IF cardinality(scope) = 0 OR EXISTS (
        SELECT
        FROM
            unnest(scope) AS s(name)
    WHERE
        NOT rbac.mine(s.name)) OR EXISTS (
SELECT
FROM
    unnest(tables) AS n(name)
    LEFT JOIN config.tables AS t ON n.name = t.name
WHERE
    t.name IS NULL OR NOT rbac.mine(t.schema)) THEN
        RAISE EXCEPTION 'The token has no access to what the run asks for'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    RETURN scope;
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
CREATE OR REPLACE FUNCTION syncs.control_run(action text, run text)
    RETURNS void
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $function$
DECLARE
    allowed text[] := CASE action
    WHEN 'cancel_run' THEN
        ARRAY['PENDING', 'ENQUEUED', 'DELAYED']
    WHEN 'resume_run' THEN
        ARRAY['CANCELLED', 'MAX_RECOVERY_ATTEMPTS_EXCEEDED']
    END;
BEGIN
    IF allowed IS NULL THEN
        RAISE EXCEPTION 'Unknown action %', action
            USING ERRCODE = 'PT400';
    END IF;

    PERFORM
        syncs.guard_run(run, allowed);

    PERFORM
        dbos.enqueue_workflow(workflow_name => action, queue_name => 'control', positional_args => ARRAY[to_json(run)], authenticated_user => syncs.username());
END
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION syncs.guard_run(run text, allowed text[])
    RETURNS void
    LANGUAGE plpgsql
    STABLE
    SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $function$
DECLARE
    run_status text;
BEGIN
    IF NOT rbac.can('control_sync') THEN
        RAISE EXCEPTION 'The token lacks the control_sync permission'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    SELECT
        w.status
    INTO
        run_status
    FROM
        dbos.workflow_status AS w
    WHERE
        w.workflow_uuid = run
        AND w.name = 'run_sync'
        AND syncs.sees(w.workflow_uuid, NULL);

    IF run_status IS NULL THEN
        RAISE EXCEPTION 'No such run'
            USING ERRCODE = 'PT404';
    END IF;

    IF NOT run_status = ANY (allowed) THEN
        RAISE EXCEPTION 'The run is %', run_status
            USING ERRCODE = 'PT409';
    END IF;
END
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION syncs.guard_schedule(target text)
    RETURNS void
    LANGUAGE plpgsql
    STABLE
    SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $function$
DECLARE
    target_schema text := syncs.schedule_schema(target);
BEGIN
    IF NOT rbac.can('control_sync') THEN
        RAISE EXCEPTION 'The token lacks the control_sync permission'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    IF target_schema IS NULL OR NOT rbac.mine(target_schema) OR NOT EXISTS (
        SELECT
        FROM
            config.schemas AS s
        WHERE
            s.name = target_schema) OR NOT EXISTS (
    SELECT
    FROM
        dbos.workflow_schedules AS w
    WHERE
        w.schedule_name = target) THEN
        RAISE EXCEPTION 'No such schedule'
            USING ERRCODE = 'PT404';
    END IF;
END
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION syncs.control_schedule(action text, target text)
    RETURNS void
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $function$
BEGIN
    IF action NOT IN('pause_schedule', 'resume_schedule') THEN
        RAISE EXCEPTION 'Unknown action %', action
            USING ERRCODE = 'PT400';
    END IF;

    PERFORM
        syncs.guard_schedule(target);

    PERFORM
        dbos.enqueue_workflow(workflow_name => action, queue_name => 'control', positional_args => ARRAY[to_json(target)], authenticated_user => syncs.username());
END
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION syncs.set_schedule(schedule_name text, cron text)
    RETURNS void
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $function$
BEGIN
    PERFORM
        syncs.guard_schedule(schedule_name);

    PERFORM
        dbos.enqueue_workflow(workflow_name => 'set_schedule', queue_name => 'control', positional_args => ARRAY[to_json(schedule_name), to_json(cron)], authenticated_user => syncs.username());
END
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION syncs.schedule_schema(schedule_name text)
    RETURNS text
    LANGUAGE sql
    IMMUTABLE PARALLEL SAFE
    AS $function$
    SELECT
        CASE WHEN starts_with(schedule_name, 'sync-')
            AND length(schedule_name) > 5 THEN
            substr(schedule_name, 6)
        END
$function$;

-- +goose StatementEnd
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
CREATE OR REPLACE FUNCTION syncs.username()
    RETURNS text
    LANGUAGE sql
    STABLE
    AS $function$
    SELECT
        coalesce(c ->> 'preferred_username', c ->> 'sub', CURRENT_USER)
    FROM(
        SELECT
            nullif(current_setting('request.jwt.claims', TRUE), '')::jsonb AS c) AS t
$function$;

-- +goose StatementEnd
-- +goose ENVSUB ON
REVOKE ALL ON FUNCTION syncs.start_sync(text[], text[]) FROM public;

REVOKE ALL ON FUNCTION syncs.start_scope(text[], text[]) FROM public;

REVOKE ALL ON FUNCTION syncs.retry_run(text) FROM public;

REVOKE ALL ON FUNCTION syncs.control_run(text, text) FROM public;

REVOKE ALL ON FUNCTION syncs.guard_run(text, text[]) FROM public;

REVOKE ALL ON FUNCTION syncs.guard_schedule(text) FROM public;

REVOKE ALL ON FUNCTION syncs.control_schedule(text, text) FROM public;

REVOKE ALL ON FUNCTION syncs.set_schedule(text, text) FROM public;

REVOKE ALL ON FUNCTION syncs.schedule_schema(text) FROM public;

REVOKE ALL ON FUNCTION syncs.sees(text, text) FROM public;

REVOKE ALL ON FUNCTION syncs.username() FROM public;

GRANT EXECUTE ON FUNCTION syncs.sees(text, text) TO "${AUTH_USER_ROLE}";

GRANT EXECUTE ON FUNCTION syncs.schedule_schema(text) TO "${AUTH_USER_ROLE}";

GRANT EXECUTE ON FUNCTION syncs.username() TO "${AUTH_USER_ROLE}";

REVOKE ALL ON FUNCTION syncs.start_sync(text[], text[]) FROM "${AUTH_USER_ROLE}";

REVOKE ALL ON FUNCTION syncs.start_scope(text[], text[]) FROM "${AUTH_USER_ROLE}";

REVOKE ALL ON FUNCTION syncs.retry_run(text) FROM "${AUTH_USER_ROLE}";

REVOKE ALL ON FUNCTION syncs.control_run(text, text) FROM "${AUTH_USER_ROLE}";

REVOKE ALL ON FUNCTION syncs.guard_run(text, text[]) FROM "${AUTH_USER_ROLE}";

REVOKE ALL ON FUNCTION syncs.guard_schedule(text) FROM "${AUTH_USER_ROLE}";

REVOKE ALL ON FUNCTION syncs.control_schedule(text, text) FROM "${AUTH_USER_ROLE}";

REVOKE ALL ON FUNCTION syncs.set_schedule(text, text) FROM "${AUTH_USER_ROLE}";

-- +goose ENVSUB OFF
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION config.record_change()
    RETURNS trigger
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $function$
DECLARE
    old_json jsonb := CASE WHEN TG_OP <> 'INSERT' THEN
        to_jsonb(OLD) - 'rule_group' - 'sort_order'
    END;
    new_json jsonb := CASE WHEN TG_OP <> 'DELETE' THEN
        to_jsonb(NEW) - 'rule_group' - 'sort_order'
    END;
    changed jsonb := coalesce(new_json, old_json);
    in_schema text;
BEGIN
    in_schema := CASE TG_TABLE_NAME
    WHEN 'projects' THEN
        ''
    WHEN 'schemas' THEN
        changed ->> 'name'
    WHEN 'tables' THEN
        changed ->> 'schema'
    ELSE
        (
            SELECT
                t.schema
            FROM
                config.tables AS t
            WHERE
                t.name = changed ->> 'table_name')
    END;

    IF in_schema IS NULL THEN
        RETURN NULL;
    END IF;

    INSERT INTO config.audit(changed_by, action, object, schema_name, key, old_row, new_row)
        VALUES (syncs.username(), lower(TG_OP), TG_TABLE_NAME, in_schema, coalesce(changed ->> 'name',(changed ->> 'table_name') || '.' ||(changed ->> 'column_name')), old_json, new_json);

    RETURN NULL;
END
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION config.stamp()
    RETURNS trigger
    LANGUAGE plpgsql
    AS $function$
BEGIN
    NEW.updated_at := now();
    NEW.updated_by := syncs.username();
    RETURN new;
END
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION syncs.run(
    action text,
    id text DEFAULT NULL,
    schemas text[] DEFAULT NULL,
    tables text[] DEFAULT NULL
)
    RETURNS jsonb
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path = pg_catalog, pg_temp
    AS $$
DECLARE
    result text := id;
BEGIN
    IF action IS NULL OR action NOT IN ('start', 'cancel', 'resume', 'retry') THEN
        RAISE EXCEPTION 'Unknown sync action'
            USING ERRCODE = 'PT400';
    END IF;
    IF action = 'start' THEN
        IF id IS NOT NULL THEN
            RAISE EXCEPTION 'Start does not accept an id'
                USING ERRCODE = 'PT400';
        END IF;
        result := syncs.start_sync(coalesce(schemas, '{}'), coalesce(tables, '{}'));
    ELSE
        IF id IS NULL OR btrim(id) = '' OR schemas IS NOT NULL OR tables IS NOT NULL THEN
            RAISE EXCEPTION 'This sync action needs an id and accepts no schemas or tables'
                USING ERRCODE = 'PT400';
        END IF;
        CASE action
        WHEN 'cancel' THEN
            PERFORM
                syncs.control_run('cancel_run', id);
        WHEN 'resume' THEN
            PERFORM
                syncs.control_run('resume_run', id);
        WHEN 'retry' THEN
            result := syncs.retry_run(id);
        END CASE;
    END IF;
    RETURN jsonb_build_object('action', action, 'id', result);
END
$$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION syncs.schedule(
    action text, name text DEFAULT NULL, cron text DEFAULT NULL
)
    RETURNS jsonb
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path = pg_catalog, pg_temp
    AS $$
BEGIN
    IF action IS NULL OR action NOT IN('set', 'pause', 'resume') OR name IS NULL OR btrim(name) = '' THEN
        RAISE EXCEPTION 'A schedule action and name are required'
            USING ERRCODE = 'PT400';
    END IF;
    IF action = 'set' THEN
        IF cron IS NULL OR btrim(cron) = '' THEN
            RAISE EXCEPTION 'Set needs a cron expression'
                USING ERRCODE = 'PT400';
        END IF;
        PERFORM
            syncs.set_schedule(name, cron);
    ELSE
        IF cron IS NOT NULL THEN
            RAISE EXCEPTION 'Only set accepts a cron expression'
                USING ERRCODE = 'PT400';
        END IF;
        IF action = 'pause' THEN
            PERFORM
                syncs.control_schedule('pause_schedule', name);
        ELSE
            PERFORM
                syncs.control_schedule('resume_schedule', name);
        END IF;
    END IF;
    RETURN jsonb_build_object('action', action, 'name', name);
END
$$;

-- +goose StatementEnd
COMMENT ON FUNCTION syncs.run(text, text, text[], text[]) IS
'Start, cancel, resume or retry a sync run
Runs as the owner. The helper that it calls checks start_sync or control_sync and the scope of the token.';

COMMENT ON FUNCTION syncs.schedule(text, text, text) IS
'Set, pause or resume a sync schedule
Runs as the owner. The helper that it calls checks control_sync and the schema of the schedule.';

-- +goose Down

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION syncs.username() SET SCHEMA data_proxy;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION syncs.sees(workflow text, partition_key text) SET SCHEMA data_proxy;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION syncs.schedule_schema(schedule_name text) SET SCHEMA data_proxy;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION syncs.set_schedule(schedule_name text, cron text) SET SCHEMA data_proxy;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION syncs.control_schedule(action text, target text) SET SCHEMA data_proxy;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION syncs.guard_schedule(target text) SET SCHEMA data_proxy;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION syncs.guard_run(run text, allowed text[]) SET SCHEMA data_proxy;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION syncs.control_run(action text, run text) SET SCHEMA data_proxy;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION syncs.retry_run(run text) SET SCHEMA data_proxy;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION syncs.start_scope(schemas text[], tables text[]) SET SCHEMA data_proxy;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION syncs.start_sync(schemas text[], tables text[]) SET SCHEMA data_proxy;

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.start_sync(
    schemas text[] DEFAULT '{}'::text[], tables text[] DEFAULT '{}'::text[]
)
    RETURNS text
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $function$
DECLARE
    scope text[] := data_proxy.start_scope(schemas, tables);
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

    run := dbos.enqueue_workflow(workflow_name => 'run_sync', queue_name => 'sync', positional_args => ARRAY[to_json(now()), json_build_object('schemas', scope, 'tables', tables)], authenticated_user => data_proxy.username());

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
CREATE OR REPLACE FUNCTION data_proxy.start_scope(
    schemas text[] DEFAULT '{}'::text[], tables text[] DEFAULT '{}'::text[]
)
    RETURNS text[]
    LANGUAGE plpgsql
    STABLE
    SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $function$
DECLARE
    scope text[] := schemas;
BEGIN
    IF NOT rbac.can('start_sync') THEN
        RAISE EXCEPTION 'The token lacks the start_sync permission'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    IF cardinality(scope) = 0 AND cardinality(tables) > 0 THEN
        scope := ARRAY ( SELECT DISTINCT
                t.schema
            FROM
                config.tables AS t
            WHERE
                t.name = ANY (tables));
    ELSIF cardinality(scope) = 0 THEN
        scope := ARRAY (
            SELECT
                s.name
            FROM
                config.schemas AS s
            WHERE
                rbac.mine(s.name)
            ORDER BY
                s.name);
    END IF;

    IF cardinality(scope) = 0 OR EXISTS (
        SELECT
        FROM
            unnest(scope) AS s(name)
    WHERE
        NOT rbac.mine(s.name)) OR EXISTS (
SELECT
FROM
    unnest(tables) AS n(name)
    LEFT JOIN config.tables AS t ON n.name = t.name
WHERE
    t.name IS NULL OR NOT rbac.mine(t.schema)) THEN
        RAISE EXCEPTION 'The token has no access to what the run asks for'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    RETURN scope;
END
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.retry_run(run text)
    RETURNS text
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $function$
DECLARE
    scope text[];
BEGIN
    PERFORM
        data_proxy.guard_run(run, ARRAY['SUCCESS', 'ERROR', 'CANCELLED', 'MAX_RECOVERY_ATTEMPTS_EXCEEDED']);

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

    RETURN data_proxy.start_sync(scope, '{}');
END
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.control_run(action text, run text)
    RETURNS void
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $function$
DECLARE
    allowed text[] := CASE action
    WHEN 'cancel_run' THEN
        ARRAY['PENDING', 'ENQUEUED', 'DELAYED']
    WHEN 'resume_run' THEN
        ARRAY['CANCELLED', 'MAX_RECOVERY_ATTEMPTS_EXCEEDED']
    END;
BEGIN
    IF allowed IS NULL THEN
        RAISE EXCEPTION 'Unknown action %', action
            USING ERRCODE = 'PT400';
    END IF;

    PERFORM
        data_proxy.guard_run(run, allowed);

    PERFORM
        dbos.enqueue_workflow(workflow_name => action, queue_name => 'control', positional_args => ARRAY[to_json(run)], authenticated_user => data_proxy.username());
END
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.guard_run(run text, allowed text[])
    RETURNS void
    LANGUAGE plpgsql
    STABLE
    SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $function$
DECLARE
    run_status text;
BEGIN
    IF NOT rbac.can('control_sync') THEN
        RAISE EXCEPTION 'The token lacks the control_sync permission'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    SELECT
        w.status
    INTO
        run_status
    FROM
        dbos.workflow_status AS w
    WHERE
        w.workflow_uuid = run
        AND w.name = 'run_sync'
        AND data_proxy.sees(w.workflow_uuid, NULL);

    IF run_status IS NULL THEN
        RAISE EXCEPTION 'No such run'
            USING ERRCODE = 'PT404';
    END IF;

    IF NOT run_status = ANY (allowed) THEN
        RAISE EXCEPTION 'The run is %', run_status
            USING ERRCODE = 'PT409';
    END IF;
END
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.guard_schedule(target text)
    RETURNS void
    LANGUAGE plpgsql
    STABLE
    SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $function$
DECLARE
    target_schema text := data_proxy.schedule_schema(target);
BEGIN
    IF NOT rbac.can('control_sync') THEN
        RAISE EXCEPTION 'The token lacks the control_sync permission'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    IF target_schema IS NULL OR NOT rbac.mine(target_schema) OR NOT EXISTS (
        SELECT
        FROM
            config.schemas AS s
        WHERE
            s.name = target_schema) OR NOT EXISTS (
    SELECT
    FROM
        dbos.workflow_schedules AS w
    WHERE
        w.schedule_name = target) THEN
        RAISE EXCEPTION 'No such schedule'
            USING ERRCODE = 'PT404';
    END IF;
END
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.control_schedule(action text, target text)
    RETURNS void
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $function$
BEGIN
    IF action NOT IN('pause_schedule', 'resume_schedule') THEN
        RAISE EXCEPTION 'Unknown action %', action
            USING ERRCODE = 'PT400';
    END IF;

    PERFORM
        data_proxy.guard_schedule(target);

    PERFORM
        dbos.enqueue_workflow(workflow_name => action, queue_name => 'control', positional_args => ARRAY[to_json(target)], authenticated_user => data_proxy.username());
END
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.set_schedule(schedule_name text, cron text)
    RETURNS void
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $function$
BEGIN
    PERFORM
        data_proxy.guard_schedule(schedule_name);

    PERFORM
        dbos.enqueue_workflow(workflow_name => 'set_schedule', queue_name => 'control', positional_args => ARRAY[to_json(schedule_name), to_json(cron)], authenticated_user => data_proxy.username());
END
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.schedule_schema(schedule_name text)
    RETURNS text
    LANGUAGE sql
    IMMUTABLE PARALLEL SAFE
    AS $function$
    SELECT
        CASE WHEN starts_with(schedule_name, 'sync-')
            AND length(schedule_name) > 5 THEN
            substr(schedule_name, 6)
        END
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.sees(workflow text, partition_key text)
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
CREATE OR REPLACE FUNCTION data_proxy.username()
    RETURNS text
    LANGUAGE sql
    STABLE
    AS $function$
    SELECT
        coalesce(c ->> 'preferred_username', c ->> 'sub', CURRENT_USER)
    FROM(
        SELECT
            nullif(current_setting('request.jwt.claims', TRUE), '')::jsonb AS c) AS t
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION config.record_change()
    RETURNS trigger
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $function$
DECLARE
    old_json jsonb := CASE WHEN TG_OP <> 'INSERT' THEN
        to_jsonb(OLD) - 'rule_group' - 'sort_order'
    END;
    new_json jsonb := CASE WHEN TG_OP <> 'DELETE' THEN
        to_jsonb(NEW) - 'rule_group' - 'sort_order'
    END;
    changed jsonb := coalesce(new_json, old_json);
    in_schema text;
BEGIN
    in_schema := CASE TG_TABLE_NAME
    WHEN 'projects' THEN
        ''
    WHEN 'schemas' THEN
        changed ->> 'name'
    WHEN 'tables' THEN
        changed ->> 'schema'
    ELSE
        (
            SELECT
                t.schema
            FROM
                config.tables AS t
            WHERE
                t.name = changed ->> 'table_name')
    END;

    IF in_schema IS NULL THEN
        RETURN NULL;
    END IF;

    INSERT INTO config.audit(changed_by, action, object, schema_name, key, old_row, new_row)
        VALUES (data_proxy.username(), lower(TG_OP), TG_TABLE_NAME, in_schema, coalesce(changed ->> 'name',(changed ->> 'table_name') || '.' ||(changed ->> 'column_name')), old_json, new_json);

    RETURN NULL;
END
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION config.stamp()
    RETURNS trigger
    LANGUAGE plpgsql
    AS $function$
BEGIN
    NEW.updated_at := now();
    NEW.updated_by := data_proxy.username();
    RETURN new;
END
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION syncs.run(
    action text,
    id text DEFAULT NULL::text,
    schemas text[] DEFAULT NULL::text[],
    tables text[] DEFAULT NULL::text[]
)
    RETURNS jsonb
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $function$
DECLARE
    result text := id;
BEGIN
    IF action IS NULL OR action NOT IN ('start', 'cancel', 'resume', 'retry') THEN
        RAISE EXCEPTION 'Unknown sync action'
            USING ERRCODE = 'PT400';
    END IF;
    IF action = 'start' THEN
        IF id IS NOT NULL THEN
            RAISE EXCEPTION 'Start does not accept an id'
                USING ERRCODE = 'PT400';
        END IF;
        result := data_proxy.start_sync(coalesce(schemas, '{}'), coalesce(tables, '{}'));
    ELSE
        IF id IS NULL OR btrim(id) = '' OR schemas IS NOT NULL OR tables IS NOT NULL THEN
            RAISE EXCEPTION 'This sync action needs an id and accepts no schemas or tables'
                USING ERRCODE = 'PT400';
        END IF;
        CASE action
        WHEN 'cancel' THEN
            PERFORM
                data_proxy.control_run('cancel_run', id);
        WHEN 'resume' THEN
            PERFORM
                data_proxy.control_run('resume_run', id);
        WHEN 'retry' THEN
            result := data_proxy.retry_run(id);
        END CASE;
    END IF;
    RETURN jsonb_build_object('action', action, 'id', result);
END
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION syncs.schedule(
    action text, name text DEFAULT NULL::text, cron text DEFAULT NULL::text
)
    RETURNS jsonb
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $function$
BEGIN
    IF action IS NULL OR action NOT IN('set', 'pause', 'resume') OR name IS NULL OR btrim(name) = '' THEN
        RAISE EXCEPTION 'A schedule action and name are required'
            USING ERRCODE = 'PT400';
    END IF;
    IF action = 'set' THEN
        IF cron IS NULL OR btrim(cron) = '' THEN
            RAISE EXCEPTION 'Set needs a cron expression'
                USING ERRCODE = 'PT400';
        END IF;
        PERFORM
            data_proxy.set_schedule(name, cron);
    ELSE
        IF cron IS NOT NULL THEN
            RAISE EXCEPTION 'Only set accepts a cron expression'
                USING ERRCODE = 'PT400';
        END IF;
        IF action = 'pause' THEN
            PERFORM
                data_proxy.control_schedule('pause_schedule', name);
        ELSE
            PERFORM
                data_proxy.control_schedule('resume_schedule', name);
        END IF;
    END IF;
    RETURN jsonb_build_object('action', action, 'name', name);
END
$function$;

-- +goose StatementEnd
-- +goose ENVSUB ON
GRANT EXECUTE ON FUNCTION data_proxy.start_sync(text[], text[]) TO "${AUTH_USER_ROLE}";

GRANT EXECUTE ON FUNCTION data_proxy.start_scope(text[], text[]) TO "${AUTH_USER_ROLE}";

GRANT EXECUTE ON FUNCTION data_proxy.retry_run(text) TO "${AUTH_USER_ROLE}";

GRANT EXECUTE ON FUNCTION data_proxy.control_run(text, text) TO "${AUTH_USER_ROLE}";

GRANT EXECUTE ON FUNCTION data_proxy.guard_run(text, text[]) TO "${AUTH_USER_ROLE}";

GRANT EXECUTE ON FUNCTION data_proxy.guard_schedule(text) TO "${AUTH_USER_ROLE}";

GRANT EXECUTE ON FUNCTION data_proxy.control_schedule(
    text, text
) TO "${AUTH_USER_ROLE}";

GRANT EXECUTE ON FUNCTION data_proxy.set_schedule(text, text) TO "${AUTH_USER_ROLE}";

GRANT EXECUTE ON FUNCTION data_proxy.schedule_schema(text) TO "${AUTH_USER_ROLE}";

GRANT EXECUTE ON FUNCTION data_proxy.sees(text, text) TO "${AUTH_USER_ROLE}";

GRANT EXECUTE ON FUNCTION data_proxy.username() TO "${AUTH_USER_ROLE}";

-- +goose ENVSUB OFF
