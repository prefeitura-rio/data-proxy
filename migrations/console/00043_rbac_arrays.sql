-- +goose Up
-- Store token permissions and schema scopes as arrays.
-- Keep known permission names in a table instead of generated SQL.

-- Goose rolls back the entire migration if this statement fails.
-- squawk-ignore prefer-robust-stmts
CREATE TABLE rbac.known (
    permission text PRIMARY KEY CHECK (permission <> '')
);

COMMENT ON TABLE rbac.known IS
'Every permission that rbac.toml defines
load_rbac.sql replaces the rows at each load. rbac.can() raises for a name that is not in the table.';

COMMENT ON COLUMN rbac.known.permission IS
'Known permission name from the role configuration';

INSERT INTO rbac.known (permission)
SELECT DISTINCT unnest(permissions)
FROM
    rbac.roles;

ALTER TABLE rbac.roles
    -- The hard cut converts this metadata before removing its old representation.
    -- squawk-ignore ban-drop-column,prefer-robust-stmts
    DROP COLUMN wrapped;

-- A function call, not a subquery, so that the planner still inlines rbac.can() into the query.
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION rbac.known_permissions()
    RETURNS text[]
    LANGUAGE sql
    STABLE
    SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $$
    SELECT
        coalesce(array_agg(permission), '{}')
    FROM
        rbac.known
$$;

-- +goose StatementEnd
COMMENT ON FUNCTION rbac.known_permissions() IS
'List every permission that rbac.toml defines
rbac.can() calls it only for a permission that the token does not hold.';

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION rbac.can(feature text)
    RETURNS boolean
    LANGUAGE sql
    STABLE PARALLEL SAFE
    AS $$
    SELECT
        CASE WHEN feature = ANY(coalesce(nullif(current_setting('rbac.permissions', TRUE), '')::text[], '{}')) THEN
            TRUE
        WHEN feature = ANY(rbac.known_permissions()) THEN
            FALSE
        ELSE
            rbac.unknown(feature)
        END
$$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION rbac.mine(schema_name text, project_name text)
    RETURNS boolean
    LANGUAGE sql
    STABLE PARALLEL SAFE
    AS $$
    SELECT
        coalesce(nullif(current_setting('rbac.project', TRUE), '') IS NOT NULL
            AND(current_setting('rbac.project', TRUE) = '*'
                OR project_name IS NULL
                OR project_name = current_setting('rbac.project', TRUE))
            AND((schema_name <> ''
                AND strpos(schema_name, ',') = 0
                AND(current_setting('rbac.project', TRUE) = '*'
                    OR starts_with(schema_name, current_setting('rbac.project', TRUE) || '__'))
                AND('grant_all' = ANY(nullif(current_setting('rbac.permissions', TRUE), '')::text[])
                    OR schema_name = ANY(nullif(current_setting('rbac.schemas', TRUE), '')::text[])
                    OR schema_name || ':*' = ANY(nullif(current_setting('rbac.schemas', TRUE), '')::text[])
                    OR '*' = ANY(nullif(current_setting('rbac.schemas', TRUE), '')::text[])))
            OR(coalesce(schema_name, '') = ''
                    AND(current_setting('rbac.project', TRUE) = '*'
                        OR project_name = current_setting('rbac.project', TRUE)))), FALSE)
$$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION rbac.whole(schema_name text)
    RETURNS boolean
    LANGUAGE sql
    STABLE PARALLEL SAFE
    AS $$
    SELECT
        coalesce(nullif(current_setting('rbac.project', TRUE), '') IS NOT NULL
            AND schema_name <> ''
            AND strpos(schema_name, ',') = 0
            AND(current_setting('rbac.project', TRUE) = '*'
                OR starts_with(schema_name, current_setting('rbac.project', TRUE) || '__'))
            AND(schema_name || ':*' = ANY(nullif(current_setting('rbac.schemas', TRUE), '')::text[])
                OR '*' = ANY(nullif(current_setting('rbac.schemas', TRUE), '')::text[])), FALSE)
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
    v_normalized text[];
BEGIN
    PERFORM
        set_config('rbac.permissions', coalesce((
                SELECT
                    permissions::text
                FROM rbac.roles
                WHERE
                    name = current_setting('app.claim_role', TRUE)), ''), TRUE);
    PERFORM
        set_config('rbac.project', v_project, TRUE);
    PERFORM
        set_config('rbac.projects', '', TRUE);
    SELECT
        array_agg(
            CASE WHEN entry = '*'
                OR v_project = '*' THEN
                entry
            ELSE
                v_project || '__' || entry
            END ORDER BY entry COLLATE "C")
    INTO
        v_normalized
    FROM
        unnest(string_to_array(v_schemas, ',')) AS item(entry);
    PERFORM
        set_config('rbac.schemas', coalesce(v_normalized::text, ''), TRUE);
END
$$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION console.permissions()
    RETURNS text[]
    LANGUAGE sql
    STABLE
    AS $$
    SELECT
        coalesce(nullif(current_setting('rbac.permissions', TRUE), '')::text[], '{}')
$$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.in_reach(p_scope ltree)
    RETURNS boolean
    LANGUAGE sql
    STABLE
    SET search_path TO 'pg_catalog', 'public'
    AS $$
    SELECT
        CASE nlevel(p_scope)
        WHEN 0 THEN
            FALSE
        WHEN 1 THEN
            rbac.mine(NULL, p_scope::text)
            AND('grant_all' = ANY(nullif(current_setting('rbac.permissions', TRUE), '')::text[])
                OR '*' = ANY(nullif(current_setting('rbac.schemas', TRUE), '')::text[]))
        ELSE
            rbac.mine(subpath(p_scope, 0, 1)::text || '__' || subpath(p_scope, 1, 1)::text, subpath(p_scope, 0, 1)::text)
        END
$$;

-- +goose StatementEnd
-- +goose Down
-- The comma strings come back from the arrays. The next load_rbac.sql of the older chart fills wrapped.
ALTER TABLE rbac.roles
    -- Goose rolls back the entire migration if this statement fails.
    -- squawk-ignore prefer-robust-stmts
    ADD COLUMN wrapped text NOT NULL DEFAULT '';

UPDATE
    rbac.roles
SET
    wrapped = CASE WHEN cardinality(permissions) = 0 THEN
        ''
    ELSE
        ',' || array_to_string(permissions, ',') || ','
    END;

ALTER TABLE rbac.roles
    -- Publishers supply this value after the transition or rollback.
    -- squawk-ignore ban-drop-default,prefer-robust-stmts
    ALTER COLUMN wrapped DROP DEFAULT;

COMMENT ON COLUMN rbac.roles.wrapped IS
'Legacy comma-delimited permission names';

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION rbac.can(feature text)
    RETURNS boolean
    LANGUAGE sql
    STABLE PARALLEL SAFE
    AS $$
    SELECT
        CASE WHEN feature IS NULL
            OR feature = ''
            OR strpos(feature, ',') > 0 THEN
            rbac.unknown(feature)
        WHEN strpos(coalesce(current_setting('rbac.permissions', TRUE), ''), ',' || feature || ',') > 0 THEN
            TRUE
        WHEN feature = ANY(rbac.known_permissions()) THEN
            FALSE
        ELSE
            rbac.unknown(feature)
        END
$$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION rbac.mine(schema_name text, project_name text)
    RETURNS boolean
    LANGUAGE sql
    STABLE PARALLEL SAFE
    AS $$
    SELECT
        coalesce(nullif(current_setting('rbac.project', TRUE), '') IS NOT NULL
            AND(current_setting('rbac.project', TRUE) = '*'
                OR project_name IS NULL
                OR project_name = current_setting('rbac.project', TRUE))
            AND((schema_name <> ''
                AND strpos(schema_name, ',') = 0
                AND(current_setting('rbac.project', TRUE) = '*'
                    OR starts_with(schema_name, current_setting('rbac.project', TRUE) || '__'))
                AND(strpos(coalesce(current_setting('rbac.permissions', TRUE), ''), ',grant_all,') > 0
                    OR strpos(coalesce(current_setting('rbac.schemas', TRUE), ''), ',' || schema_name || ',') > 0
                    OR strpos(coalesce(current_setting('rbac.schemas', TRUE), ''), ',' || schema_name || ':*,') > 0
                    OR strpos(coalesce(current_setting('rbac.schemas', TRUE), ''), ',*,') > 0))
            OR(coalesce(schema_name, '') = ''
                    AND(current_setting('rbac.project', TRUE) = '*'
                        OR project_name = current_setting('rbac.project', TRUE)))), FALSE)
$$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION rbac.whole(schema_name text)
    RETURNS boolean
    LANGUAGE sql
    STABLE PARALLEL SAFE
    AS $$
    SELECT
        coalesce(nullif(current_setting('rbac.project', TRUE), '') IS NOT NULL
            AND schema_name <> ''
            AND strpos(schema_name, ',') = 0
            AND(current_setting('rbac.project', TRUE) = '*'
                OR starts_with(schema_name, current_setting('rbac.project', TRUE) || '__'))
            AND(strpos(coalesce(current_setting('rbac.schemas', TRUE), ''), ',' || schema_name || ':*,') > 0
                OR strpos(coalesce(current_setting('rbac.schemas', TRUE), ''), ',*,') > 0), FALSE)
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
    PERFORM
        set_config('rbac.permissions', coalesce((
                SELECT
                    wrapped
                FROM rbac.roles
                WHERE
                    name = current_setting('app.claim_role', TRUE)), ''), TRUE);
    PERFORM
        set_config('rbac.project', v_project, TRUE);
    PERFORM
        set_config('rbac.projects', '', TRUE);
    SELECT
        string_agg(
            CASE WHEN entry = '*'
                OR v_project = '*' THEN
                entry
            ELSE
                v_project || '__' || entry
            END, ',' ORDER BY entry COLLATE "C")
    INTO
        v_normalized
    FROM
        unnest(string_to_array(v_schemas, ',')) AS item(entry);
    PERFORM
        set_config('rbac.schemas', CASE WHEN coalesce(v_normalized, '') = '' THEN
                ''
            ELSE
                ',' || v_normalized || ','
            END, TRUE);
END
$$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION console.permissions()
    RETURNS text[]
    LANGUAGE sql
    STABLE
    AS $$
    SELECT
        string_to_array(trim(BOTH ',' FROM coalesce(current_setting('rbac.permissions', TRUE), '')), ',')
$$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.in_reach(p_scope ltree)
    RETURNS boolean
    LANGUAGE sql
    STABLE
    SET search_path TO 'pg_catalog', 'public'
    AS $$
    SELECT
        CASE nlevel(p_scope)
        WHEN 0 THEN
            FALSE
        WHEN 1 THEN
            rbac.mine(NULL, p_scope::text)
            AND(strpos(coalesce(current_setting('rbac.permissions', TRUE), ''), ',grant_all,') > 0
                OR strpos(coalesce(current_setting('rbac.schemas', TRUE), ''), ',*,') > 0)
        ELSE
            rbac.mine(subpath(p_scope, 0, 1)::text || '__' || subpath(p_scope, 1, 1)::text, subpath(p_scope, 0, 1)::text)
        END
$$;

-- +goose StatementEnd

-- Rollback removes a branch-owned function or restores its previous name.
-- squawk-ignore ban-drop-function
DROP FUNCTION rbac.known_permissions();

-- Goose rolls back the entire migration if this statement fails.
-- squawk-ignore prefer-robust-stmts
DROP TABLE rbac.known;
