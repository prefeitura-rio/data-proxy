-- +goose Up
-- Expose sync creation and lifecycle control through console.sync. Preserve run-scope
-- checks, queue behavior and execution privileges.

-- noqa: disable=CP02,LT05

ALTER FUNCTION console.start_scope(schemas text[], tables text[]) SET SCHEMA data_proxy;
ALTER FUNCTION console.start_sync(schemas text[], tables text[]) SET SCHEMA data_proxy;
ALTER FUNCTION console.guard_run(run text, allowed text[]) SET SCHEMA data_proxy;
ALTER FUNCTION console.control_run(action text, run text) SET SCHEMA data_proxy;
DROP FUNCTION console.cancel_run(text);
DROP FUNCTION console.resume_run(text);
ALTER FUNCTION console.retry_run(run text) SET SCHEMA data_proxy;
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.start_scope(schemas text[] DEFAULT '{}'::text[], tables text[] DEFAULT '{}'::text[])
RETURNS text[]
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
DECLARE
    scope text[] := schemas;
BEGIN
    IF NOT rbac.can('start_sync') THEN
        RAISE EXCEPTION 'The token lacks the start_sync permission'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    IF cardinality(scope) = 0 AND cardinality(tables) > 0 THEN
        scope := ARRAY(
            SELECT DISTINCT t.schema FROM config.tables AS t WHERE t.name = ANY (tables)
        );
    ELSIF cardinality(scope) = 0 THEN
        scope := ARRAY(
            SELECT s.name FROM config.schemas AS s
            WHERE rbac.mine(s.name) ORDER BY s.name
        );
    END IF;

    IF cardinality(scope) = 0
        OR EXISTS (SELECT FROM unnest(scope) AS s (name) WHERE NOT rbac.mine(s.name))
        OR EXISTS (
            SELECT FROM unnest(tables) AS n (name)
            LEFT JOIN config.tables AS t ON n.name = t.name
            WHERE t.name IS NULL OR NOT rbac.mine(t.schema)
        )
    THEN
        RAISE EXCEPTION 'The token has no access to what the run asks for'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    RETURN scope;
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.start_sync(schemas text[] DEFAULT '{}'::text[], tables text[] DEFAULT '{}'::text[])
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
DECLARE
    scope text[] := data_proxy.start_scope(schemas, tables);
    unknown text[];
    pending text[];
    run text;
BEGIN
    SELECT array_agg(s.name ORDER BY s.name) INTO unknown
    FROM unnest(scope) AS s (name)
    LEFT JOIN config.schemas AS c ON s.name = c.name
    WHERE c.name IS NULL;

    IF unknown IS NOT NULL THEN
        RAISE EXCEPTION 'Unknown schemas: %', array_to_string(unknown, ', ')
            USING ERRCODE = 'PT400';
    END IF;

    SELECT array_agg(s.name ORDER BY s.name) INTO pending
    FROM unnest(scope) AS s (name)
    WHERE to_regnamespace(quote_ident(s.name)) IS NULL;

    IF pending IS NOT NULL THEN
        RAISE EXCEPTION 'Schemas not provisioned yet: %', array_to_string(pending, ', ')
            USING ERRCODE = 'PT409';
    END IF;

    run := dbos.enqueue_workflow(
        workflow_name => 'run_sync',
        queue_name => 'sync',
        positional_args => ARRAY[
            to_json(now()),
            json_build_object('schemas', scope, 'tables', tables)
        ],
        authenticated_user => data_proxy.username()
    );

    INSERT INTO data_proxy.scope (workflow_id, run_id, schema_name)
    SELECT run, run, s.name FROM unnest(scope) AS s (name)
    ON CONFLICT DO NOTHING;

    RETURN run;
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.guard_run(run text, allowed text[])
RETURNS void
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
DECLARE
    run_status text;
BEGIN
    IF NOT rbac.can('control_sync') THEN
        RAISE EXCEPTION 'The token lacks the control_sync permission'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    SELECT w.status INTO run_status
    FROM dbos.workflow_status AS w
    WHERE
        w.workflow_uuid = run
        AND w.name = 'run_sync'
        AND data_proxy.sees(w.workflow_uuid, NULL);

    IF run_status IS NULL THEN
        RAISE EXCEPTION 'No such run' USING ERRCODE = 'PT404';
    END IF;

    IF NOT run_status = ANY (allowed) THEN
        RAISE EXCEPTION 'The run is %', run_status USING ERRCODE = 'PT409';
    END IF;
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.control_run(action text, run text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
DECLARE
    allowed text[] := CASE action
        WHEN 'cancel_run' THEN ARRAY['PENDING', 'ENQUEUED', 'DELAYED']
        WHEN 'resume_run' THEN ARRAY['CANCELLED', 'MAX_RECOVERY_ATTEMPTS_EXCEEDED']
    END;
BEGIN
    IF allowed IS NULL THEN
        RAISE EXCEPTION 'Unknown action %', action USING ERRCODE = 'PT400';
    END IF;

    PERFORM data_proxy.guard_run(run, allowed);

    PERFORM dbos.enqueue_workflow(
        workflow_name => action,
        queue_name => 'control',
        positional_args => ARRAY[to_json(run)],
        authenticated_user => data_proxy.username()
    );
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.retry_run(run text)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
DECLARE
    scope text[];
BEGIN
    PERFORM data_proxy.guard_run(
        run, ARRAY['SUCCESS', 'ERROR', 'CANCELLED', 'MAX_RECOVERY_ATTEMPTS_EXCEEDED']
    );

    scope := ARRAY(
        SELECT DISTINCT s.schema_name
        FROM data_proxy.scope AS s
        WHERE s.run_id = run AND rbac.mine(s.schema_name)
        ORDER BY s.schema_name
    );

    IF cardinality(scope) = 0 THEN
        RAISE EXCEPTION 'The run has no schema that the token reaches'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    RETURN data_proxy.start_sync(scope, '{}');
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION console.sync(action text, id text DEFAULT NULL::text, schemas text[] DEFAULT NULL::text[], tables text[] DEFAULT NULL::text[])
RETURNS jsonb
LANGUAGE plpgsql
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
DECLARE
    result text := id;
BEGIN
    IF action IS NULL OR action NOT IN ('start', 'cancel', 'resume', 'retry') THEN
        RAISE EXCEPTION 'Unknown sync action' USING ERRCODE = 'PT400';
    END IF;
    IF action = 'start' THEN
        IF id IS NOT NULL THEN
            RAISE EXCEPTION 'Start does not accept an id' USING ERRCODE = 'PT400';
        END IF;
        result := data_proxy.start_sync(coalesce(schemas, '{}'), coalesce(tables, '{}'));
    ELSE
        IF id IS NULL OR btrim(id) = '' OR schemas IS NOT NULL OR tables IS NOT NULL THEN
            RAISE EXCEPTION 'This sync action needs an id and accepts no schemas or tables' USING ERRCODE = 'PT400';
        END IF;
        CASE action
            WHEN 'cancel' THEN PERFORM data_proxy.control_run('cancel_run', id);
            WHEN 'resume' THEN PERFORM data_proxy.control_run('resume_run', id);
            WHEN 'retry' THEN result := data_proxy.retry_run(id);
        END CASE;
    END IF;
    RETURN jsonb_build_object('action', action, 'id', result);
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION console.sync(id text DEFAULT NULL::text)
RETURNS SETOF console.runs
LANGUAGE sql
STABLE
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
    SELECT r.* FROM console.runs r WHERE $1 IS NULL OR r.id = $1
$$;
-- +goose StatementEnd

-- noqa: disable=RF05
-- +goose ENVSUB ON
REVOKE ALL ON FUNCTION console.sync(action text, id text, schemas text[], tables text[]) FROM PUBLIC, "${AUTH_USER_ROLE}", "${AUTH_ANON_ROLE}";
GRANT EXECUTE ON FUNCTION console.sync(action text, id text, schemas text[], tables text[]) TO "${AUTH_USER_ROLE}";

REVOKE ALL ON FUNCTION console.sync(id text) FROM PUBLIC, "${AUTH_USER_ROLE}", "${AUTH_ANON_ROLE}";
GRANT EXECUTE ON FUNCTION console.sync(id text) TO "${AUTH_USER_ROLE}";

-- +goose ENVSUB OFF
-- noqa: enable=RF05

-- +goose Down
DROP FUNCTION console.sync(id text);
DROP FUNCTION console.sync(action text, id text, schemas text[], tables text[]);
ALTER FUNCTION data_proxy.start_scope(schemas text[], tables text[]) SET SCHEMA console;
ALTER FUNCTION data_proxy.start_sync(schemas text[], tables text[]) SET SCHEMA console;
ALTER FUNCTION data_proxy.guard_run(run text, allowed text[]) SET SCHEMA console;
ALTER FUNCTION data_proxy.control_run(action text, run text) SET SCHEMA console;
ALTER FUNCTION data_proxy.retry_run(run text) SET SCHEMA console;

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION console.start_scope(schemas text[] DEFAULT '{}'::text[], tables text[] DEFAULT '{}'::text[])
RETURNS text[]
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
DECLARE
    scope text[] := schemas;
BEGIN
    IF NOT rbac.can('start_sync') THEN
        RAISE EXCEPTION 'The token lacks the start_sync permission'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    IF cardinality(scope) = 0 AND cardinality(tables) > 0 THEN
        scope := ARRAY(
            SELECT DISTINCT t.schema FROM console.tables AS t WHERE t.name = ANY (tables)
        );
    ELSIF cardinality(scope) = 0 THEN
        scope := ARRAY(
            SELECT s.name FROM console.schemas AS s
            WHERE rbac.mine(s.name) ORDER BY s.name
        );
    END IF;

    IF cardinality(scope) = 0
        OR EXISTS (SELECT FROM unnest(scope) AS s (name) WHERE NOT rbac.mine(s.name))
        OR EXISTS (
            SELECT FROM unnest(tables) AS n (name)
            LEFT JOIN console.tables AS t ON n.name = t.name
            WHERE t.name IS NULL OR NOT rbac.mine(t.schema)
        )
    THEN
        RAISE EXCEPTION 'The token has no access to what the run asks for'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    RETURN scope;
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION console.start_sync(schemas text[] DEFAULT '{}'::text[], tables text[] DEFAULT '{}'::text[])
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
DECLARE
    scope text[] := console.start_scope(schemas, tables);
    unknown text[];
    pending text[];
    run text;
BEGIN
    SELECT array_agg(s.name ORDER BY s.name) INTO unknown
    FROM unnest(scope) AS s (name)
    LEFT JOIN console.schemas AS c ON s.name = c.name
    WHERE c.name IS NULL;

    IF unknown IS NOT NULL THEN
        RAISE EXCEPTION 'Unknown schemas: %', array_to_string(unknown, ', ')
            USING ERRCODE = 'PT400';
    END IF;

    SELECT array_agg(s.name ORDER BY s.name) INTO pending
    FROM unnest(scope) AS s (name)
    WHERE to_regclass(format('%I.access_policy', s.name)) IS NULL;

    IF pending IS NOT NULL THEN
        RAISE EXCEPTION 'Schemas not provisioned yet: %', array_to_string(pending, ', ')
            USING ERRCODE = 'PT409';
    END IF;

    run := dbos.enqueue_workflow(
        workflow_name => 'run_sync',
        queue_name => 'sync',
        positional_args => ARRAY[
            to_json(now()),
            json_build_object('schemas', scope, 'tables', tables)
        ],
        authenticated_user => console.username()
    );

    INSERT INTO data_proxy.scope (workflow_id, run_id, schema_name)
    SELECT run, run, s.name FROM unnest(scope) AS s (name)
    ON CONFLICT DO NOTHING;

    RETURN run;
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION console.guard_run(run text, allowed text[])
RETURNS void
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
DECLARE
    run_status text;
BEGIN
    IF NOT rbac.can('control_sync') THEN
        RAISE EXCEPTION 'The token lacks the control_sync permission'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    SELECT w.status INTO run_status
    FROM dbos.workflow_status AS w
    WHERE
        w.workflow_uuid = run
        AND w.name = 'run_sync'
        AND data_proxy.sees(w.workflow_uuid, NULL);

    IF run_status IS NULL THEN
        RAISE EXCEPTION 'No such run' USING ERRCODE = 'PT404';
    END IF;

    IF NOT run_status = ANY (allowed) THEN
        RAISE EXCEPTION 'The run is %', run_status USING ERRCODE = 'PT409';
    END IF;
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION console.control_run(action text, run text)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
DECLARE
    allowed text[] := CASE action
        WHEN 'cancel_run' THEN ARRAY['PENDING', 'ENQUEUED', 'DELAYED']
        WHEN 'resume_run' THEN ARRAY['CANCELLED', 'MAX_RECOVERY_ATTEMPTS_EXCEEDED']
    END;
BEGIN
    IF allowed IS NULL THEN
        RAISE EXCEPTION 'Unknown action %', action USING ERRCODE = 'PT400';
    END IF;

    PERFORM console.guard_run(run, allowed);

    PERFORM dbos.enqueue_workflow(
        workflow_name => action,
        queue_name => 'control',
        positional_args => ARRAY[to_json(run)],
        authenticated_user => console.username()
    );
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION console.cancel_run(run text)
RETURNS void
LANGUAGE sql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
    SELECT console.control_run('cancel_run', run)
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION console.resume_run(run text)
RETURNS void
LANGUAGE sql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
    SELECT console.control_run('resume_run', run)
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION console.retry_run(run text)
RETURNS text
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
DECLARE
    scope text[];
BEGIN
    PERFORM console.guard_run(
        run, ARRAY['SUCCESS', 'ERROR', 'CANCELLED', 'MAX_RECOVERY_ATTEMPTS_EXCEEDED']
    );

    scope := ARRAY(
        SELECT DISTINCT s.schema_name
        FROM data_proxy.scope AS s
        WHERE s.run_id = run AND rbac.mine(s.schema_name)
        ORDER BY s.schema_name
    );

    IF cardinality(scope) = 0 THEN
        RAISE EXCEPTION 'The run has no schema that the token reaches'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    RETURN console.start_sync(scope, '{}');
END
$$;
-- +goose StatementEnd

-- noqa: disable=RF05
-- +goose ENVSUB ON
REVOKE ALL ON FUNCTION console.cancel_run(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION console.cancel_run(text) TO "${AUTH_USER_ROLE}";
REVOKE ALL ON FUNCTION console.resume_run(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION console.resume_run(text) TO "${AUTH_USER_ROLE}";
-- +goose ENVSUB OFF
-- noqa: enable=RF05
