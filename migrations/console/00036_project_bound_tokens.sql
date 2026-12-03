-- +goose Up
-- Require one project and short schema names on authenticated tokens. Restrict every
-- role to that project while preserving row authorization.

-- noqa: disable=LT05

ALTER FUNCTION rbac.all_rows(text) RENAME TO whole;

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

-- +goose Down
ALTER POLICY read_scope ON config.projects USING (rbac.can('read_config') AND (rbac.mine(NULL, name) OR EXISTS (SELECT FROM config.schemas AS s
WHERE s.project = config.projects.name)));
ALTER FUNCTION rbac.whole(schema_name text) RENAME TO all_rows;

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.pre_request()
RETURNS void
LANGUAGE plpgsql
AS $$
DECLARE
    claims jsonb := coalesce(
        current_setting('request.jwt.claims', true)::jsonb,
        '{}'::jsonb
    );
    claim_name text;
    claim_value jsonb;
BEGIN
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
                ELSE trim(both '"' FROM claim_value::text)
            END,
            true
        );
    END LOOP;

    PERFORM rbac.load();

    IF coalesce(
        nullif(current_setting('request.headers', true), '')::jsonb ->> 'accept-profile',
        nullif(current_setting('request.headers', true), '')::jsonb ->> 'content-profile'
    ) = 'console' THEN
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
        (
            strpos(
                coalesce(current_setting('rbac.permissions', TRUE), ''),
                ',grant_all,'
            ) > 0
            AND (
                (schema_name <> '' AND strpos(schema_name, ',') = 0)
                OR (project_name <> '' AND strpos(project_name, ',') = 0)
            )
        )
        OR (
            schema_name <> ''
            AND strpos(schema_name, ',') = 0
            AND (
                strpos(
                    coalesce(current_setting('rbac.schemas', TRUE), ''),
                    ',' || schema_name || ','
                ) > 0
                OR strpos(
                    coalesce(current_setting('rbac.schemas', TRUE), ''),
                    ',' || schema_name || ':*,'
                ) > 0
                OR strpos(
                    coalesce(current_setting('rbac.schemas', TRUE), ''),
                    ',*,'
                ) > 0
            )
        )
        OR (
            project_name <> ''
            AND strpos(project_name, ',') = 0
            AND (
                strpos(
                    coalesce(current_setting('rbac.projects', TRUE), ''),
                    ',' || project_name || ','
                ) > 0
                OR strpos(
                    coalesce(current_setting('rbac.projects', TRUE), ''),
                    ',' || project_name || ':*,'
                ) > 0
                OR strpos(
                    coalesce(current_setting('rbac.projects', TRUE), ''),
                    ',*,'
                ) > 0
                OR strpos(
                    coalesce(current_setting('rbac.schemas', TRUE), ''),
                    ',*,'
                ) > 0
            )
        ),
        FALSE
    )
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION rbac.all_rows(schema_name text)
RETURNS boolean
LANGUAGE sql
STABLE PARALLEL SAFE
AS $$
    SELECT coalesce(
        schema_name <> ''
        AND strpos(schema_name, ',') = 0
        AND (
            strpos(
                coalesce(current_setting('rbac.schemas', TRUE), ''),
                ',' || schema_name || ':*,'
            ) > 0
            OR strpos(
                coalesce(current_setting('rbac.schemas', TRUE), ''),
                ',*,'
            ) > 0
        ),
        FALSE
    )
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
    v_schemas text := coalesce(current_setting('app.claim_schemas', TRUE), '');
    v_projects text := coalesce(current_setting('app.claim_projects', TRUE), '');
    v_expanded text;
BEGIN
    PERFORM set_config(
        'rbac.permissions',
        coalesce(
            (SELECT wrapped FROM rbac.roles WHERE name = current_setting('app.claim_role', TRUE)),
            ''
        ),
        TRUE
    );
    PERFORM set_config(
        'rbac.projects',
        CASE WHEN v_projects = '' THEN '' ELSE ',' || v_projects || ',' END,
        TRUE
    );

    IF v_projects <> '' THEN
        SELECT string_agg(item, ',' ORDER BY item COLLATE "C")
        INTO v_expanded
        FROM (
            SELECT DISTINCT
                CASE
                    WHEN c.entry = '*' THEN '*'
                    WHEN c.entry LIKE '%:*' THEN s.name || ':*'
                    ELSE s.name
                END AS item
            FROM unnest(string_to_array(v_projects, ',')) AS c (entry)
            LEFT JOIN console.schemas AS s ON s.project = regexp_replace(c.entry, ':\*$', '')
            WHERE c.entry = '*' OR s.name IS NOT NULL
        ) AS items;
    END IF;

    v_schemas := concat_ws(',', nullif(v_schemas, ''), nullif(v_expanded, ''));
    PERFORM set_config(
        'rbac.schemas',
        CASE WHEN v_schemas = '' THEN '' ELSE ',' || v_schemas || ',' END,
        TRUE
    );
END
$$;
-- +goose StatementEnd
