-- +goose Up
-- squawk-ignore-file ban-set-schema, renaming-object, prefer-robust-stmts, ban-drop-function, ban-drop-view, ban-drop-schema
-- Section 14 of refactor.txt: the console schema empties. health, synced and files move to the schema api, which
-- PostgREST serves. permissions moves to config. console.files has no wrapper, because only the console UI calls it.
-- An older provider calls console.permissions, console.health and console.synced at its start, and it ships on its own
-- schedule. Each of those three keeps a one-line wrapper for one release. A later migration drops the wrappers and
-- the schema console.
-- pre_request also reserves the name api and gives the api profile the longer timeout of the console.

CREATE SCHEMA api;
COMMENT ON SCHEMA api IS 'The public RPCs and views that serve no single concern: health, synced and files. PostgREST serves it.';

-- +goose ENVSUB ON
GRANT USAGE ON SCHEMA api TO "${AUTH_USER_ROLE}";

ALTER DEFAULT PRIVILEGES FOR ROLE "${PGUSER}" IN SCHEMA api
GRANT SELECT ON TABLES TO "${AUTH_USER_ROLE}";

ALTER DEFAULT PRIVILEGES FOR ROLE "${PGUSER}" IN SCHEMA api
GRANT EXECUTE ON FUNCTIONS TO "${AUTH_USER_ROLE}";
-- +goose ENVSUB OFF

ALTER VIEW console.health SET SCHEMA api;
ALTER VIEW console.synced SET SCHEMA api;
ALTER FUNCTION console.files(text, text) SET SCHEMA api;
ALTER FUNCTION console.permissions() SET SCHEMA config;

CREATE VIEW console.health WITH (security_invoker = TRUE) AS
SELECT
name,
schema_exists,
view_count
FROM api.health;
CREATE VIEW console.synced WITH (security_invoker = TRUE) AS
SELECT
schema,
name,
synced,
signature,
partition_count
FROM api.synced;

-- +goose StatementBegin
CREATE FUNCTION console.permissions()
RETURNS text[]
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp AS $$ SELECT config.permissions() $$;
-- +goose StatementEnd

REVOKE ALL ON FUNCTION console.permissions() FROM public;

COMMENT ON VIEW console.health IS 'Deprecated wrapper of api.health. A later migration drops it.';
COMMENT ON VIEW console.synced IS 'Deprecated wrapper of api.synced. A later migration drops it.';
COMMENT ON FUNCTION console.permissions() IS 'Deprecated wrapper of config.permissions(). A later migration drops it.';

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION postgrest.pre_request()
 RETURNS void
 LANGUAGE plpgsql
AS $function$
DECLARE
    claims jsonb := coalesce(
        nullif(current_setting('request.jwt.claims', true), '')::jsonb,
        '{}'::jsonb
    );
    headers jsonb := nullif(current_setting('request.headers', TRUE), '')::jsonb;
    claim_name text;
    claim_value jsonb;
BEGIN
    IF claims - 'role' <> '{}'::jsonb
        OR coalesce(headers ? 'authorization', FALSE) THEN
        IF claims ? 'projects'
            OR jsonb_typeof(claims -> 'project') IS DISTINCT FROM 'string'
            OR jsonb_typeof(claims -> 'schemas') IS DISTINCT FROM 'array' THEN
            RAISE EXCEPTION 'A token requires one project and a schemas array' USING ERRCODE = 'PT403';
        END IF;
        IF (claims ->> 'project' <> '*'
                AND (claims ->> 'project' !~ '^[a-z][a-z0-9]{0,29}$'
                    OR claims ->> 'project' IN ('access','config','console','rbac','dbos','schemas','syncs','postgrest','api','public','duckdb','rpc','docs','v1')))
            OR EXISTS (SELECT FROM jsonb_array_elements(claims -> 'schemas') AS item(value)
                WHERE jsonb_typeof(item.value) <> 'string'
                    OR item.value #>> '{}' !~ '^(\*|[a-z][a-z0-9_]{0,55}(:\*)?)$') THEN
            RAISE EXCEPTION 'Token scope requires a project name and short schema names' USING ERRCODE = 'PT403';
        END IF;
    END IF;
    PERFORM set_config('app.claim_project', '', TRUE);
    PERFORM set_config('app.claim_projects', '', TRUE);
    PERFORM set_config('app.claim_schemas', '', TRUE);
    PERFORM set_config('app.claim_role', '', TRUE);

    FOR claim_name, claim_value IN
        SELECT * FROM jsonb_each(claims)

        WHERE key ~ '^[A-Za-z_][A-Za-z0-9_]*$'
    LOOP
        PERFORM set_config(
            'app.claim_' || claim_name,
            CASE jsonb_typeof(claim_value)
                WHEN 'array' THEN (
                    SELECT string_agg(value, ',')
                    FROM jsonb_array_elements_text(claim_value)
                )
                WHEN 'string' THEN claim_value #>> '{}'
                ELSE claim_value::text
            END,
            true
        );
    END LOOP;

    PERFORM rbac.load();

    IF claims ->> 'project' = '*' AND NOT rbac.can('reach_projects') THEN
        RAISE EXCEPTION 'The project * needs a role that reaches every project' USING ERRCODE = 'PT403';
    END IF;

    IF coalesce(
        headers ->> 'accept-profile',
        headers ->> 'content-profile'
    ) IN ('console', 'access', 'syncs', 'api') THEN
        PERFORM set_config('statement_timeout', '30s', true);
    END IF;
END;
$function$;
-- +goose StatementEnd

COMMENT ON FUNCTION postgrest.pre_request() IS
$$PostgREST pre-request hook
Copies the JWT claims into app.claim_* settings, calls rbac.load() and sets the statement timeout of the console, syncs and api profiles.$$;

-- +goose Down
DROP FUNCTION console.permissions();
DROP VIEW console.synced;
DROP VIEW console.health;
ALTER FUNCTION config.permissions() SET SCHEMA console;
ALTER FUNCTION api.files(text, text) SET SCHEMA console;
ALTER VIEW api.synced SET SCHEMA console;
ALTER VIEW api.health SET SCHEMA console;

-- +goose ENVSUB ON
ALTER DEFAULT PRIVILEGES FOR ROLE "${PGUSER}" IN SCHEMA api
REVOKE EXECUTE ON FUNCTIONS FROM "${AUTH_USER_ROLE}";

ALTER DEFAULT PRIVILEGES FOR ROLE "${PGUSER}" IN SCHEMA api
REVOKE SELECT ON TABLES FROM "${AUTH_USER_ROLE}";
-- +goose ENVSUB OFF

DROP SCHEMA api;

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION postgrest.pre_request()
 RETURNS void
 LANGUAGE plpgsql
AS $function$
DECLARE
    claims jsonb := coalesce(
        nullif(current_setting('request.jwt.claims', true), '')::jsonb,
        '{}'::jsonb
    );
    headers jsonb := nullif(current_setting('request.headers', TRUE), '')::jsonb;
    claim_name text;
    claim_value jsonb;
BEGIN
    IF claims - 'role' <> '{}'::jsonb
        OR coalesce(headers ? 'authorization', FALSE) THEN
        IF claims ? 'projects'
            OR jsonb_typeof(claims -> 'project') IS DISTINCT FROM 'string'
            OR jsonb_typeof(claims -> 'schemas') IS DISTINCT FROM 'array' THEN
            RAISE EXCEPTION 'A token requires one project and a schemas array' USING ERRCODE = 'PT403';
        END IF;
        IF (claims ->> 'project' <> '*'
                AND (claims ->> 'project' !~ '^[a-z][a-z0-9]{0,29}$'
                    OR claims ->> 'project' IN ('access','config','console','rbac','dbos','schemas','syncs','postgrest','public','duckdb','rpc','docs','v1')))
            OR EXISTS (SELECT FROM jsonb_array_elements(claims -> 'schemas') AS item(value)
                WHERE jsonb_typeof(item.value) <> 'string'
                    OR item.value #>> '{}' !~ '^(\*|[a-z][a-z0-9_]{0,55}(:\*)?)$') THEN
            RAISE EXCEPTION 'Token scope requires a project name and short schema names' USING ERRCODE = 'PT403';
        END IF;
    END IF;
    PERFORM set_config('app.claim_project', '', TRUE);
    PERFORM set_config('app.claim_projects', '', TRUE);
    PERFORM set_config('app.claim_schemas', '', TRUE);
    PERFORM set_config('app.claim_role', '', TRUE);

    FOR claim_name, claim_value IN
        SELECT * FROM jsonb_each(claims)

        WHERE key ~ '^[A-Za-z_][A-Za-z0-9_]*$'
    LOOP
        PERFORM set_config(
            'app.claim_' || claim_name,
            CASE jsonb_typeof(claim_value)
                WHEN 'array' THEN (
                    SELECT string_agg(value, ',')
                    FROM jsonb_array_elements_text(claim_value)
                )
                WHEN 'string' THEN claim_value #>> '{}'
                ELSE claim_value::text
            END,
            true
        );
    END LOOP;

    PERFORM rbac.load();

    IF claims ->> 'project' = '*' AND NOT rbac.can('reach_projects') THEN
        RAISE EXCEPTION 'The project * needs a role that reaches every project' USING ERRCODE = 'PT403';
    END IF;

    IF coalesce(
        headers ->> 'accept-profile',
        headers ->> 'content-profile'
    ) IN ('console', 'access', 'syncs') THEN
        PERFORM set_config('statement_timeout', '30s', true);
    END IF;
END;
$function$;
-- +goose StatementEnd

COMMENT ON FUNCTION postgrest.pre_request() IS
$$PostgREST pre-request hook
Copies the JWT claims into app.claim_* settings, calls rbac.load() and sets the statement timeout of the console and syncs profiles.$$;
