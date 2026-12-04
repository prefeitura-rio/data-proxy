-- +goose Up
-- Move configuration trigger helpers into config and the username helper into
-- data_proxy. Preserve stamping, claim checks and workflow enqueue behavior.

ALTER FUNCTION console.username() SET SCHEMA data_proxy;
ALTER FUNCTION console.enqueue_once() SET SCHEMA config;
ALTER FUNCTION console.keep_claim() SET SCHEMA config;
ALTER FUNCTION console.keep_name() SET SCHEMA config;
ALTER FUNCTION console.order_rls() SET SCHEMA config;
ALTER FUNCTION console.require_claim() SET SCHEMA config;
ALTER FUNCTION console.stamp() SET SCHEMA config;
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.username()
RETURNS text
LANGUAGE sql
STABLE
AS $$
    SELECT coalesce(c ->> 'preferred_username', c ->> 'sub', current_user)
    FROM (SELECT nullif(current_setting('request.jwt.claims', TRUE), '')::jsonb AS c) AS t
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION config.enqueue_once()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
BEGIN
    IF NOT EXISTS (
        SELECT FROM dbos.workflow_status
        WHERE name = TG_ARGV[0] AND queue_name = TG_ARGV[1] AND status = 'ENQUEUED'
    ) THEN
        PERFORM dbos.enqueue_workflow(
            workflow_name => TG_ARGV[0], queue_name => TG_ARGV[1]
        );
    END IF;
    RETURN NULL;
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION config.keep_claim()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
BEGIN
    IF EXISTS (
        SELECT 1
        FROM config.rls AS r
        INNER JOIN config.tables AS t ON r.table_name = t.name
        WHERE t.schema = new.name
    ) THEN
        RAISE EXCEPTION 'Schema % has rls rules, so it needs a claim', new.name
            USING ERRCODE = 'check_violation';
    END IF;
    RETURN new;
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION config.keep_name()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF new.name IS DISTINCT FROM old.name
        OR new.project IS DISTINCT FROM old.project
        OR new.short_name IS DISTINCT FROM old.short_name THEN
        RAISE EXCEPTION 'The name of schema % can''t change: delete it and add it again', old.name
            USING ERRCODE = 'check_violation';
    END IF;
    RETURN new;
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION config.order_rls()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    new.sort_order := coalesce(new.sort_order, new.id::integer);
    RETURN new;
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION config.require_claim()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
BEGIN
    IF NOT EXISTS (
        SELECT 1
        FROM config.tables AS t
        INNER JOIN config.schemas AS s ON t.schema = s.name
        WHERE t.name = new.table_name AND s.claim IS NOT NULL
        FOR SHARE OF s
    ) THEN
        RAISE EXCEPTION 'The schema of table % has no claim, so it can''t have rls rules',
            new.table_name USING ERRCODE = 'check_violation';
    END IF;
    RETURN new;
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION config.stamp()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    new.updated_at := now();
    new.updated_by := data_proxy.username();
    RETURN new;
END
$$;
-- +goose StatementEnd

-- +goose Down
ALTER FUNCTION data_proxy.username() SET SCHEMA console;
ALTER FUNCTION config.stamp() SET SCHEMA console;
ALTER FUNCTION config.require_claim() SET SCHEMA console;
ALTER FUNCTION config.keep_claim() SET SCHEMA console;
ALTER FUNCTION config.keep_name() SET SCHEMA console;
ALTER FUNCTION config.enqueue_once() SET SCHEMA console;
ALTER FUNCTION config.order_rls() SET SCHEMA console;

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION console.username()
RETURNS text
LANGUAGE sql
STABLE
AS $$
    SELECT coalesce(c ->> 'preferred_username', c ->> 'sub', current_user)
    FROM (SELECT nullif(current_setting('request.jwt.claims', TRUE), '')::jsonb AS c) AS t
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION console.stamp()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    new.updated_at := now();
    new.updated_by := console.username();
    RETURN new;
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION console.require_claim()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
BEGIN
    IF NOT EXISTS (
        SELECT 1
        FROM console.tables AS t
        INNER JOIN console.schemas AS s ON t.schema = s.name
        WHERE t.name = new.table_name AND s.claim IS NOT NULL
        FOR SHARE OF s
    ) THEN
        RAISE EXCEPTION 'The schema of table % has no claim, so it can''t have rls rules',
            new.table_name USING ERRCODE = 'check_violation';
    END IF;
    RETURN new;
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION console.keep_claim()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
BEGIN
    IF EXISTS (
        SELECT 1
        FROM console.rls AS r
        INNER JOIN console.tables AS t ON r.table_name = t.name
        WHERE t.schema = new.name
    ) THEN
        RAISE EXCEPTION 'Schema % has rls rules, so it needs a claim', new.name
            USING ERRCODE = 'check_violation';
    END IF;
    RETURN new;
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION console.keep_name()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF new.name IS DISTINCT FROM old.name
        OR new.project IS DISTINCT FROM old.project
        OR new.short_name IS DISTINCT FROM old.short_name THEN
        RAISE EXCEPTION 'The name of schema % can''t change: delete it and add it again', old.name
            USING ERRCODE = 'check_violation';
    END IF;
    RETURN new;
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION console.enqueue_once()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
BEGIN
    IF NOT EXISTS (
        SELECT FROM dbos.workflow_status
        WHERE name = TG_ARGV[0] AND queue_name = TG_ARGV[1] AND status = 'ENQUEUED'
    ) THEN
        PERFORM dbos.enqueue_workflow(
            workflow_name => TG_ARGV[0], queue_name => TG_ARGV[1]
        );
    END IF;
    RETURN NULL;
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION console.order_rls()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    new.sort_order := coalesce(new.sort_order, new.id::integer);
    RETURN new;
END
$$;
-- +goose StatementEnd
