-- +goose Up
-- Group PostgREST hooks in their own private schema.
-- Preserve old names while existing workers finish their release.
CREATE SCHEMA postgrest;

COMMENT ON SCHEMA postgrest IS
'Private PostgREST request and schema reload hooks
The hooks of PostgREST: the pre-request function and the schema reload. No HTTP route.';

-- +goose ENVSUB ON
GRANT USAGE ON SCHEMA postgrest TO "${AUTH_ANON_ROLE}", "${AUTH_USER_ROLE}";

-- +goose ENVSUB OFF

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION data_proxy.pre_request() SET SCHEMA postgrest;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION data_proxy.reload_postgrest() SET SCHEMA postgrest;

-- The same release updates callers while PostgreSQL preserves object identity.
-- squawk-ignore renaming-object
ALTER FUNCTION postgrest.reload_postgrest() RENAME TO reload;

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION postgrest.pre_request()
    RETURNS void
    LANGUAGE plpgsql
    AS $function$
DECLARE
    claims jsonb := coalesce(nullif(current_setting('request.jwt.claims', TRUE), '')::jsonb, '{}'::jsonb);
    headers jsonb := nullif(current_setting('request.headers', TRUE), '')::jsonb;
    claim_name text;
    claim_value jsonb;
BEGIN
    IF claims - 'role' <> '{}'::jsonb OR coalesce(headers ? 'authorization', FALSE) THEN
        IF claims ? 'projects' OR jsonb_typeof(claims -> 'project') IS DISTINCT FROM 'string' OR jsonb_typeof(claims -> 'schemas') IS DISTINCT FROM 'array' THEN
            RAISE EXCEPTION 'A token requires one project and a schemas array'
                USING ERRCODE = 'PT403';
        END IF;
        IF (claims ->> 'project' <> '*' AND (claims ->> 'project' !~ '^[a-z][a-z0-9]{0,29}$' OR claims ->> 'project' IN ('access', 'config', 'console', 'rbac', 'dbos', 'schemas', 'syncs', 'postgrest', 'public', 'duckdb', 'rpc', 'docs', 'v1'))) OR EXISTS (
    SELECT
    FROM
        jsonb_array_elements(claims -> 'schemas') AS item(value)
WHERE
    jsonb_typeof(item.value) <> 'string' OR item.value #>> '{}' !~ '^(\*|[a-z][a-z0-9_]{0,55}(:\*)?)$') THEN
            RAISE EXCEPTION 'Token scope requires a project name and short schema names'
                USING ERRCODE = 'PT403';
        END IF;
    END IF;
    PERFORM
        set_config('app.claim_project', '', TRUE);
    PERFORM
        set_config('app.claim_projects', '', TRUE);
    PERFORM
        set_config('app.claim_schemas', '', TRUE);
    PERFORM
        set_config('app.claim_role', '', TRUE);

    FOR claim_name,
    claim_value IN
    SELECT
        *
    FROM
        jsonb_each(claims)
    WHERE
        key ~ '^[A-Za-z_][A-Za-z0-9_]*$' LOOP
            PERFORM
                set_config('app.claim_' || claim_name, CASE jsonb_typeof(claim_value)
                    WHEN 'array' THEN
                    (
                        SELECT
                            string_agg(value, ',')
                        FROM jsonb_array_elements_text(claim_value))
                    WHEN 'string' THEN
                        claim_value #>> '{}'
                    ELSE
                        claim_value::text
                    END, TRUE);
        END LOOP;

    PERFORM
        rbac.load();

    IF claims ->> 'project' = '*' AND NOT rbac.can('reach_projects') THEN
        RAISE EXCEPTION 'The project * needs a role that reaches every project'
            USING ERRCODE = 'PT403';
    END IF;

    IF coalesce(headers ->> 'accept-profile', headers ->> 'content-profile') IN ('console', 'access', 'syncs') THEN
        PERFORM
            set_config('statement_timeout', '30s', TRUE);
    END IF;
END;
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.pre_request()
    RETURNS void
    LANGUAGE sql
    AS $function$ SELECT postgrest.pre_request() $function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.reload_postgrest()
    RETURNS void
    LANGUAGE sql
    AS $function$ SELECT postgrest.reload() $function$;

-- +goose StatementEnd
REVOKE ALL ON FUNCTION data_proxy.reload_postgrest() FROM public;

COMMENT ON FUNCTION postgrest.pre_request() IS
'PostgREST pre-request hook
Copies the JWT claims into app.claim_* settings, calls rbac.load() and sets the statement timeout of the console and syncs profiles.';

COMMENT ON FUNCTION postgrest.reload() IS
'Reload PostgREST after every standby replays
Waits with data_proxy.wait_for_standbys(), then sends NOTIFY pgrst.';

COMMENT ON FUNCTION data_proxy.pre_request() IS
'Compatibility wrapper of postgrest.pre_request()
Retain for one release while older PostgREST and sync workers use this name.';

COMMENT ON FUNCTION data_proxy.reload_postgrest() IS
'Compatibility wrapper of postgrest.reload()
Retain for one release while older PostgREST and sync workers use this name.';

-- +goose Down

-- Rollback removes a branch-owned function or restores its previous name.
-- squawk-ignore ban-drop-function
DROP FUNCTION data_proxy.pre_request();

-- Rollback removes a branch-owned function or restores its previous name.
-- squawk-ignore ban-drop-function
DROP FUNCTION data_proxy.reload_postgrest();

-- The same release updates callers while PostgreSQL preserves object identity.
-- squawk-ignore renaming-object
ALTER FUNCTION postgrest.reload() RENAME TO reload_postgrest;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION postgrest.reload_postgrest() SET SCHEMA data_proxy;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION postgrest.pre_request() SET SCHEMA data_proxy;

COMMENT ON FUNCTION data_proxy.pre_request() IS
'PostgREST pre-request hook
Copies the JWT claims into app.claim_* settings, calls rbac.load() and sets the statement timeout of the console profile.';

COMMENT ON FUNCTION data_proxy.reload_postgrest() IS
'Reload PostgREST after every standby replays
Waits with data_proxy.wait_for_standbys(), then sends NOTIFY pgrst.';

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.pre_request()
    RETURNS void
    LANGUAGE plpgsql
    AS $function$
DECLARE
    claims jsonb := coalesce(nullif(current_setting('request.jwt.claims', TRUE), '')::jsonb, '{}'::jsonb);
    headers jsonb := nullif(current_setting('request.headers', TRUE), '')::jsonb;
    claim_name text;
    claim_value jsonb;
BEGIN
    IF claims - 'role' <> '{}'::jsonb OR coalesce(headers ? 'authorization', FALSE) THEN
        IF claims ? 'projects' OR jsonb_typeof(claims -> 'project') IS DISTINCT FROM 'string' OR jsonb_typeof(claims -> 'schemas') IS DISTINCT FROM 'array' THEN
            RAISE EXCEPTION 'A token requires one project and a schemas array'
                USING ERRCODE = 'PT403';
        END IF;
        IF (claims ->> 'project' <> '*' AND (claims ->> 'project' !~ '^[a-z][a-z0-9]{0,29}$' OR claims ->> 'project' IN ('access', 'config', 'console', 'rbac', 'dbos', 'public', 'duckdb', 'rpc', 'docs', 'v1'))) OR EXISTS (
    SELECT
    FROM
        jsonb_array_elements(claims -> 'schemas') AS item(value)
WHERE
    jsonb_typeof(item.value) <> 'string' OR item.value #>> '{}' !~ '^(\*|[a-z][a-z0-9_]{0,55}(:\*)?)$') THEN
            RAISE EXCEPTION 'Token scope requires a project name and short schema names'
                USING ERRCODE = 'PT403';
        END IF;
    END IF;
    PERFORM
        set_config('app.claim_project', '', TRUE);
    PERFORM
        set_config('app.claim_projects', '', TRUE);
    PERFORM
        set_config('app.claim_schemas', '', TRUE);
    PERFORM
        set_config('app.claim_role', '', TRUE);

    FOR claim_name,
    claim_value IN
    SELECT
        *
    FROM
        jsonb_each(claims)
    WHERE
        key ~ '^[A-Za-z_][A-Za-z0-9_]*$' LOOP
            PERFORM
                set_config('app.claim_' || claim_name, CASE jsonb_typeof(claim_value)
                    WHEN 'array' THEN
                    (
                        SELECT
                            string_agg(value, ',')
                        FROM jsonb_array_elements_text(claim_value))
                    WHEN 'string' THEN
                        claim_value #>> '{}'
                    ELSE
                        claim_value::text
                    END, TRUE);
        END LOOP;

    PERFORM
        rbac.load();

    IF claims ->> 'project' = '*' AND NOT rbac.can('reach_projects') THEN
        RAISE EXCEPTION 'The project * needs a role that reaches every project'
            USING ERRCODE = 'PT403';
    END IF;

    IF coalesce(headers ->> 'accept-profile', headers ->> 'content-profile') IN ('console', 'access') THEN
        PERFORM
            set_config('statement_timeout', '30s', TRUE);
    END IF;
END;
$function$;

-- +goose StatementEnd

-- Rollback removes the schema after returning or removing its objects.
-- squawk-ignore ban-drop-schema
DROP SCHEMA postgrest;
