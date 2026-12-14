-- +goose Up
-- squawk-ignore-file ban-set-schema, renaming-object, ban-drop-function, ban-drop-schema
-- Section 14 of refactor.txt: the two PostgREST hooks leave data_proxy for a schema of their own. PostgREST does not
-- serve it, so neither function is an HTTP route. PostgREST calls postgrest.pre_request before each request.
-- The old names stay as thin wrappers for one release, so a running PostgREST and a running sync keep working while
-- the pods roll. A later migration drops the wrappers.
-- pre_request also reserves the names schemas and syncs, and gives the syncs profile the longer timeout of the console.

CREATE SCHEMA postgrest;
COMMENT ON SCHEMA postgrest IS 'The hooks of PostgREST: the pre-request function and the schema reload. No HTTP route.';
-- +goose ENVSUB ON
GRANT USAGE ON SCHEMA postgrest TO "${AUTH_ANON_ROLE}", "${AUTH_USER_ROLE}";
-- +goose ENVSUB OFF

ALTER FUNCTION data_proxy.pre_request() SET SCHEMA postgrest;
ALTER FUNCTION data_proxy.reload_postgrest() SET SCHEMA postgrest;
ALTER FUNCTION postgrest.reload_postgrest() RENAME TO reload;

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
$$PostgREST pre-request hook
Copies the JWT claims into app.claim_* settings, calls rbac.load() and sets the statement timeout of the console and syncs profiles.$$;
COMMENT ON FUNCTION postgrest.reload() IS
$$Reload PostgREST after every standby replays
Waits with data_proxy.wait_for_standbys(), then sends NOTIFY pgrst.$$;
COMMENT ON FUNCTION data_proxy.pre_request() IS 'Deprecated wrapper of postgrest.pre_request(). A later migration drops it.';
COMMENT ON FUNCTION data_proxy.reload_postgrest() IS 'Deprecated wrapper of postgrest.reload(). A later migration drops it.';

-- +goose Down
DROP FUNCTION data_proxy.pre_request();
DROP FUNCTION data_proxy.reload_postgrest();
ALTER FUNCTION postgrest.reload() RENAME TO reload_postgrest;
ALTER FUNCTION postgrest.reload_postgrest() SET SCHEMA data_proxy;
ALTER FUNCTION postgrest.pre_request() SET SCHEMA data_proxy;
COMMENT ON FUNCTION data_proxy.pre_request() IS
$$PostgREST pre-request hook
Copies the JWT claims into app.claim_* settings, calls rbac.load() and sets the statement timeout of the console profile.$$;
COMMENT ON FUNCTION data_proxy.reload_postgrest() IS
$$Reload PostgREST after every standby replays
Waits with data_proxy.wait_for_standbys(), then sends NOTIFY pgrst.$$;
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.pre_request()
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
                    OR claims ->> 'project' IN ('access','config','console','rbac','dbos','public','duckdb','rpc','docs','v1')))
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
    ) IN ('console', 'access') THEN
        PERFORM set_config('statement_timeout', '30s', true);
    END IF;
END;
$function$;
-- +goose StatementEnd

DROP SCHEMA postgrest;
