-- +goose Up
-- Expose schedule reads and lifecycle control through console.schedule. Authorize
-- each operation in SQL and let DBOS parse cron expressions in the queued workflow.

-- noqa: disable=CP02,LT05

ALTER FUNCTION console.schedule_schema(schedule_name text) SET SCHEMA data_proxy;
ALTER FUNCTION console.guard_schedule(target text) SET SCHEMA data_proxy;
ALTER FUNCTION console.control_schedule(action text, target text) SET SCHEMA data_proxy;
ALTER FUNCTION console.set_schedule(schedule_name text, cron text) SET SCHEMA data_proxy;
DROP FUNCTION console.pause_schedule(text);
DROP FUNCTION console.resume_schedule(text);
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.schedule_schema(schedule_name text)
RETURNS text
LANGUAGE sql
IMMUTABLE PARALLEL SAFE
AS $$
    SELECT CASE
        WHEN starts_with(schedule_name, 'sync-') AND length(schedule_name) > 5
            THEN substr(schedule_name, 6)
    END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.guard_schedule(target text)
RETURNS void
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
DECLARE
    target_schema text := data_proxy.schedule_schema(target);
BEGIN
    IF NOT rbac.can('control_sync') THEN
        RAISE EXCEPTION 'The token lacks the control_sync permission'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    IF target_schema IS NULL
        OR NOT rbac.mine(target_schema)
        OR NOT EXISTS (SELECT FROM config.schemas AS s WHERE s.name = target_schema)
        OR NOT EXISTS (
            SELECT FROM dbos.workflow_schedules AS w WHERE w.schedule_name = target
        )
    THEN
        RAISE EXCEPTION 'No such schedule' USING ERRCODE = 'PT404';
    END IF;
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.control_schedule(action text, target text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
BEGIN
    IF action NOT IN ('pause_schedule', 'resume_schedule') THEN
        RAISE EXCEPTION 'Unknown action %', action USING ERRCODE = 'PT400';
    END IF;

    PERFORM data_proxy.guard_schedule(target);

    PERFORM dbos.enqueue_workflow(
        workflow_name => action,
        queue_name => 'control',
        positional_args => ARRAY[to_json(target)],
        authenticated_user => data_proxy.username()
    );
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.set_schedule(schedule_name text, cron text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
BEGIN
    PERFORM data_proxy.guard_schedule(schedule_name);


    PERFORM dbos.enqueue_workflow(
        workflow_name => 'set_schedule',
        queue_name => 'control',
        positional_args => ARRAY[to_json(schedule_name), to_json(cron)],
        authenticated_user => data_proxy.username()
    );
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION console.schedule(action text, name text DEFAULT NULL::text, cron text DEFAULT NULL::text)
RETURNS jsonb
LANGUAGE plpgsql
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
BEGIN
    IF action IS NULL OR action NOT IN ('set', 'pause', 'resume') OR name IS NULL OR btrim(name) = '' THEN
        RAISE EXCEPTION 'A schedule action and name are required' USING ERRCODE = 'PT400';
    END IF;
    IF action = 'set' THEN
        IF cron IS NULL OR btrim(cron) = '' THEN
            RAISE EXCEPTION 'Set needs a cron expression' USING ERRCODE = 'PT400';
        END IF;
        PERFORM data_proxy.set_schedule(name, cron);
    ELSE
        IF cron IS NOT NULL THEN
            RAISE EXCEPTION 'Only set accepts a cron expression' USING ERRCODE = 'PT400';
        END IF;
        IF action = 'pause' THEN PERFORM data_proxy.control_schedule('pause_schedule', name);
        ELSE PERFORM data_proxy.control_schedule('resume_schedule', name);
        END IF;
    END IF;
    RETURN jsonb_build_object('action', action, 'name', name);
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION console.schedule(name text DEFAULT NULL::text)
RETURNS SETOF console.schedules
LANGUAGE sql
STABLE
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
    SELECT s.* FROM console.schedules s WHERE $1 IS NULL OR s.name = $1
$$;
-- +goose StatementEnd

-- noqa: disable=RF05
-- +goose ENVSUB ON
REVOKE ALL ON FUNCTION console.schedule(action text, name text, cron text) FROM PUBLIC, "${AUTH_USER_ROLE}", "${AUTH_ANON_ROLE}";
GRANT EXECUTE ON FUNCTION console.schedule(action text, name text, cron text) TO "${AUTH_USER_ROLE}";

REVOKE ALL ON FUNCTION console.schedule(name text) FROM PUBLIC, "${AUTH_USER_ROLE}", "${AUTH_ANON_ROLE}";
GRANT EXECUTE ON FUNCTION console.schedule(name text) TO "${AUTH_USER_ROLE}";

-- +goose ENVSUB OFF
-- noqa: enable=RF05

-- +goose Down
DROP FUNCTION console.schedule(name text);
DROP FUNCTION console.schedule(action text, name text, cron text);
ALTER FUNCTION data_proxy.schedule_schema(schedule_name text) SET SCHEMA console;
ALTER FUNCTION data_proxy.guard_schedule(target text) SET SCHEMA console;
ALTER FUNCTION data_proxy.control_schedule(action text, target text) SET SCHEMA console;
ALTER FUNCTION data_proxy.set_schedule(schedule_name text, cron text) SET SCHEMA console;

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION console.schedule_schema(schedule_name text)
RETURNS text
LANGUAGE sql
IMMUTABLE PARALLEL SAFE
AS $$
    SELECT CASE
        WHEN starts_with(schedule_name, 'sync-') AND length(schedule_name) > 5
            THEN substr(schedule_name, 6)
    END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION console.guard_schedule(target text)
RETURNS void
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
DECLARE
    target_schema text := console.schedule_schema(target);
BEGIN
    IF NOT rbac.can('control_sync') THEN
        RAISE EXCEPTION 'The token lacks the control_sync permission'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    IF target_schema IS NULL
        OR NOT rbac.mine(target_schema)
        OR NOT EXISTS (SELECT FROM console.schemas AS s WHERE s.name = target_schema)
        OR NOT EXISTS (
            SELECT FROM dbos.workflow_schedules AS w WHERE w.schedule_name = target
        )
    THEN
        RAISE EXCEPTION 'No such schedule' USING ERRCODE = 'PT404';
    END IF;
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION console.control_schedule(action text, target text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
BEGIN
    IF action NOT IN ('pause_schedule', 'resume_schedule') THEN
        RAISE EXCEPTION 'Unknown action %', action USING ERRCODE = 'PT400';
    END IF;

    PERFORM console.guard_schedule(target);

    PERFORM dbos.enqueue_workflow(
        workflow_name => action,
        queue_name => 'control',
        positional_args => ARRAY[to_json(target)],
        authenticated_user => console.username()
    );
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION console.pause_schedule(schedule_name text)
RETURNS void
LANGUAGE sql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
    SELECT console.control_schedule('pause_schedule', schedule_name)
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION console.resume_schedule(schedule_name text)
RETURNS void
LANGUAGE sql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
    SELECT console.control_schedule('resume_schedule', schedule_name)
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION console.set_schedule(schedule_name text, cron text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
BEGIN
    PERFORM console.guard_schedule(schedule_name);

    IF cron !~ '^[0-9A-Za-z*/,?#-]+( [0-9A-Za-z*/,?#-]+){4,5}$' THEN
        RAISE EXCEPTION 'The cron needs 5 or 6 fields, separated by spaces'
            USING ERRCODE = 'PT400';
    END IF;

    PERFORM dbos.enqueue_workflow(
        workflow_name => 'set_schedule',
        queue_name => 'control',
        positional_args => ARRAY[to_json(schedule_name), to_json(cron)],
        authenticated_user => console.username()
    );
END
$$;
-- +goose StatementEnd

-- noqa: disable=RF05
-- +goose ENVSUB ON
REVOKE ALL ON FUNCTION console.pause_schedule(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION console.pause_schedule(text) TO "${AUTH_USER_ROLE}";
REVOKE ALL ON FUNCTION console.resume_schedule(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION console.resume_schedule(text) TO "${AUTH_USER_ROLE}";
-- +goose ENVSUB OFF
-- noqa: enable=RF05
