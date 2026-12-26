-- +goose Up
-- Lets the operations login read every permission and schema, so jobs call the user functions
-- without a token. The login is a member of the role rbac, which the CNPG Cluster
-- creates and grants. Only that membership matters, and no token role does.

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
    IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'rbac')
        AND pg_has_role(session_user, 'rbac', 'MEMBER') THEN
        PERFORM set_config('rbac.permissions', rbac.known_permissions()::text, TRUE);
        PERFORM set_config('rbac.project', '*', TRUE);
        PERFORM set_config('rbac.projects', '', TRUE);
        PERFORM set_config('rbac.schemas', ARRAY['*']::text, TRUE);
        RETURN;
    END IF;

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

COMMENT ON FUNCTION rbac.load() IS
'Copy the token claims into the rbac settings, or give a member of rbac every permission and schema';

-- +goose Down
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
