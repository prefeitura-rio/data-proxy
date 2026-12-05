-- +goose Up
-- Let a token with the permission reach_projects carry the project *.
-- That token reaches every project. Every other role stays bound to its project.

-- noqa: disable=LT05

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.pre_request()
RETURNS void
LANGUAGE plpgsql
AS $$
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
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION rbac.mine(schema_name text, project_name text)
RETURNS boolean
LANGUAGE sql
STABLE PARALLEL SAFE
AS $$
    SELECT coalesce(
        nullif(current_setting('rbac.project', TRUE), '') IS NOT NULL
        AND (
            current_setting('rbac.project', TRUE) = '*'
            OR project_name IS NULL
            OR project_name = current_setting('rbac.project', TRUE)
        )
        AND (
            (schema_name <> '' AND strpos(schema_name, ',') = 0
                AND (
                    current_setting('rbac.project', TRUE) = '*'
                    OR starts_with(schema_name, current_setting('rbac.project', TRUE) || '__')
                )
                AND (
                    strpos(coalesce(current_setting('rbac.permissions', TRUE), ''), ',grant_all,') > 0
                    OR strpos(coalesce(current_setting('rbac.schemas', TRUE), ''), ',' || schema_name || ',') > 0
                    OR strpos(coalesce(current_setting('rbac.schemas', TRUE), ''), ',' || schema_name || ':*,') > 0
                    OR strpos(coalesce(current_setting('rbac.schemas', TRUE), ''), ',*,') > 0
                ))
            OR (coalesce(schema_name, '') = ''
                AND (current_setting('rbac.project', TRUE) = '*' OR project_name = current_setting('rbac.project', TRUE)))
        ), FALSE)
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION rbac.whole(schema_name text)
RETURNS boolean
LANGUAGE sql
STABLE PARALLEL SAFE
AS $$
    SELECT coalesce(
        nullif(current_setting('rbac.project', TRUE), '') IS NOT NULL
        AND schema_name <> '' AND strpos(schema_name, ',') = 0
        AND (
            current_setting('rbac.project', TRUE) = '*'
            OR starts_with(schema_name, current_setting('rbac.project', TRUE) || '__')
        )
        AND (
            strpos(coalesce(current_setting('rbac.schemas', TRUE), ''), ',' || schema_name || ':*,') > 0
            OR strpos(coalesce(current_setting('rbac.schemas', TRUE), ''), ',*,') > 0
        ), FALSE)
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION rbac.load()
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
DECLARE
    v_project text := coalesce(current_setting('app.claim_project', TRUE), '');
    v_schemas text := coalesce(current_setting('app.claim_schemas', TRUE), '');
    v_normalized text;
BEGIN
    PERFORM set_config('rbac.permissions', coalesce(
        (SELECT wrapped FROM rbac.roles WHERE name = current_setting('app.claim_role', TRUE)), ''), TRUE);
    PERFORM set_config('rbac.project', v_project, TRUE);
    PERFORM set_config('rbac.projects', '', TRUE);
    SELECT string_agg(CASE WHEN entry = '*' OR v_project = '*' THEN entry
        ELSE v_project || '__' || entry END, ',' ORDER BY entry COLLATE "C")
    INTO v_normalized
    FROM unnest(string_to_array(v_schemas, ',')) AS item(entry);
    PERFORM set_config('rbac.schemas', CASE WHEN coalesce(v_normalized, '') = '' THEN ''
        ELSE ',' || v_normalized || ',' END, TRUE);
END
$$;
-- +goose StatementEnd

ALTER POLICY read_scope ON config.projects USING (rbac.can('read_config') AND rbac.mine(NULL, name));

-- +goose Down

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.pre_request()
RETURNS void
LANGUAGE plpgsql
AS $$
DECLARE
    claims jsonb := coalesce(
        nullif(current_setting('request.jwt.claims', true), '')::jsonb,
        '{}'::jsonb
    );
    headers jsonb := nullif(current_setting('request.headers', TRUE), '')::jsonb;
    claim_name text;
    claim_value jsonb;
BEGIN
    -- Anonymous health and the explicit proxy configuration projection have no token scope.
    IF claims - 'role' <> '{}'::jsonb
        OR coalesce(headers ? 'authorization', FALSE) THEN
        IF claims ? 'projects'
            OR jsonb_typeof(claims -> 'project') IS DISTINCT FROM 'string'
            OR jsonb_typeof(claims -> 'schemas') IS DISTINCT FROM 'array' THEN
            RAISE EXCEPTION 'A token requires one project and a schemas array' USING ERRCODE = 'PT403';
        END IF;
        IF claims ->> 'project' !~ '^[a-z][a-z0-9]{0,29}$'
            OR claims ->> 'project' IN ('access','config','console','rbac','dbos','public','duckdb','rpc','docs','v1')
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

    IF coalesce(
        headers ->> 'accept-profile',
        headers ->> 'content-profile'
    ) IN ('console', 'access') THEN
        PERFORM set_config('statement_timeout', '30s', true);
    END IF;
END;
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION rbac.load()
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
DECLARE
    v_project text := coalesce(current_setting('app.claim_project', TRUE), '');
    v_schemas text := coalesce(current_setting('app.claim_schemas', TRUE), '');
    v_normalized text;
BEGIN
    PERFORM set_config('rbac.permissions', coalesce(
        (SELECT wrapped FROM rbac.roles WHERE name = current_setting('app.claim_role', TRUE)), ''), TRUE);
    PERFORM set_config('rbac.project', v_project, TRUE);
    PERFORM set_config('rbac.projects', '', TRUE);
    SELECT string_agg(CASE WHEN entry = '*' THEN '*'
        ELSE v_project || '__' || entry END, ',' ORDER BY entry COLLATE "C")
    INTO v_normalized
    FROM unnest(string_to_array(v_schemas, ',')) AS item(entry);
    PERFORM set_config('rbac.schemas', CASE WHEN coalesce(v_normalized, '') = '' THEN ''
        ELSE ',' || v_normalized || ',' END, TRUE);
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION rbac.mine(schema_name text, project_name text)
RETURNS boolean
LANGUAGE sql
STABLE PARALLEL SAFE
AS $$
    SELECT coalesce(
        nullif(current_setting('rbac.project', TRUE), '') IS NOT NULL
        AND (project_name IS NULL OR project_name = current_setting('rbac.project', TRUE))
        AND (
            (schema_name <> '' AND strpos(schema_name, ',') = 0
                AND starts_with(schema_name, current_setting('rbac.project', TRUE) || '__')
                AND (
                    strpos(coalesce(current_setting('rbac.permissions', TRUE), ''), ',grant_all,') > 0
                    OR strpos(coalesce(current_setting('rbac.schemas', TRUE), ''), ',' || schema_name || ',') > 0
                    OR strpos(coalesce(current_setting('rbac.schemas', TRUE), ''), ',' || schema_name || ':*,') > 0
                    OR strpos(coalesce(current_setting('rbac.schemas', TRUE), ''), ',*,') > 0
                ))
            OR (coalesce(schema_name, '') = '' AND project_name = current_setting('rbac.project', TRUE))
        ), FALSE)
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION rbac.whole(schema_name text)
RETURNS boolean
LANGUAGE sql
STABLE PARALLEL SAFE
AS $$
    SELECT coalesce(
        nullif(current_setting('rbac.project', TRUE), '') IS NOT NULL
        AND schema_name <> '' AND strpos(schema_name, ',') = 0
        AND starts_with(schema_name, current_setting('rbac.project', TRUE) || '__')
        AND (
            strpos(coalesce(current_setting('rbac.schemas', TRUE), ''), ',' || schema_name || ':*,') > 0
            OR strpos(coalesce(current_setting('rbac.schemas', TRUE), ''), ',*,') > 0
        ), FALSE)
$$;
-- +goose StatementEnd

ALTER POLICY read_scope ON config.projects USING (rbac.can('read_config') AND name = current_setting('rbac.project', TRUE));
