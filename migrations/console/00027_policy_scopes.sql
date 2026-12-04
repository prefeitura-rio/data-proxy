-- +goose Up
-- Apply policy scope permissions and compute subject digests for cache identity.
-- Advance the policy revision when grants change.

-- noqa: disable=CP02,LT05

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.covers(p_scope ltree, p_path text)
RETURNS boolean
LANGUAGE sql
IMMUTABLE PARALLEL SAFE
SET search_path TO 'pg_catalog', 'public'
AS $$
    SELECT p_scope @> text2ltree(p_path)
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.in_reach(p_scope ltree)
RETURNS boolean
LANGUAGE sql
STABLE
SET search_path TO 'pg_catalog', 'public'
AS $$
    SELECT CASE nlevel(p_scope)
        WHEN 0 THEN FALSE
        WHEN 1 THEN rbac.mine(NULL, p_scope::text) AND (
            strpos(coalesce(current_setting('rbac.permissions', TRUE), ''), ',grant_all,') > 0
            OR strpos(coalesce(current_setting('rbac.schemas', TRUE), ''), ',*,') > 0
        )
        ELSE rbac.mine(subpath(p_scope, 0, 1)::text || '__' || subpath(p_scope, 1, 1)::text,
            subpath(p_scope, 0, 1)::text)
    END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.scopes()
RETURNS jsonb
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
BEGIN
    IF EXISTS (SELECT FROM config.schemas s WHERE s.claim IS DISTINCT FROM 'preferred_username') THEN
        RETURN '{}'::jsonb;
    END IF;
    RETURN (
        SELECT coalesce(jsonb_object_agg(subject, digest), '{}'::jsonb)
        FROM (
            SELECT subject, encode(sha256(convert_to(jsonb_agg(
                jsonb_build_array(scope::text, unit_type,
                    CASE WHEN range IS NULL THEN jsonb_build_object('unit', unit_id)
                    ELSE jsonb_build_object('range', range) END)
                ORDER BY scope::text COLLATE "C", unit_type COLLATE "C", unit_id COLLATE "C", range::text COLLATE "C"
            )::text, 'UTF8')), 'hex') AS digest
            FROM access.policy GROUP BY subject
        ) AS digests
    );
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION access.bump_revision()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
BEGIN
    UPDATE rbac.revision SET value = value + 1;
    RETURN NULL;
END
$$;
-- +goose StatementEnd

CREATE POLICY read_scope ON access.policy FOR SELECT
USING (rbac.can('read_policy') AND data_proxy.in_reach(scope));
CREATE POLICY insert_scope ON access.policy FOR INSERT
WITH CHECK (rbac.can('create_policy') AND data_proxy.in_reach(scope));
CREATE POLICY update_scope ON access.policy FOR UPDATE
USING (rbac.can('edit_policy') AND data_proxy.in_reach(scope))
WITH CHECK (rbac.can('edit_policy') AND data_proxy.in_reach(scope));
CREATE POLICY delete_scope ON access.policy FOR DELETE
USING (rbac.can('delete_policy') AND data_proxy.in_reach(scope));
CREATE POLICY read_scope ON access.log FOR SELECT
USING (rbac.can('read_policy') AND data_proxy.in_reach(scope));
CREATE TRIGGER bump_revision AFTER INSERT OR UPDATE OR DELETE ON access.policy FOR EACH STATEMENT EXECUTE FUNCTION access.bump_revision();
UPDATE rbac.revision SET value = value + 1;
-- noqa: disable=RF05
-- +goose ENVSUB ON
REVOKE ALL ON FUNCTION data_proxy.covers(p_scope ltree, p_path text) FROM PUBLIC, "${AUTH_USER_ROLE}", "${AUTH_ANON_ROLE}";
GRANT EXECUTE ON FUNCTION data_proxy.covers(p_scope ltree, p_path text) TO "${AUTH_USER_ROLE}";

REVOKE ALL ON FUNCTION data_proxy.in_reach(p_scope ltree) FROM PUBLIC, "${AUTH_USER_ROLE}", "${AUTH_ANON_ROLE}";
GRANT EXECUTE ON FUNCTION data_proxy.in_reach(p_scope ltree) TO "${AUTH_USER_ROLE}";

REVOKE ALL ON FUNCTION access.bump_revision() FROM PUBLIC, "${AUTH_USER_ROLE}", "${AUTH_ANON_ROLE}";

-- +goose ENVSUB OFF
-- noqa: enable=RF05

-- +goose Down
DROP POLICY read_scope ON access.policy;
DROP POLICY insert_scope ON access.policy;
DROP POLICY update_scope ON access.policy;
DROP POLICY delete_scope ON access.policy;
DROP POLICY read_scope ON access.log;
DROP TRIGGER bump_revision ON access.policy;
DROP FUNCTION data_proxy.covers(p_scope ltree, p_path text);
DROP FUNCTION data_proxy.in_reach(p_scope ltree);
DROP FUNCTION access.bump_revision();

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.scopes()
RETURNS jsonb
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
DECLARE
    v_union text;
    v_result jsonb;
BEGIN

    IF EXISTS (
        SELECT 1 FROM console.schemas AS s
        WHERE to_regclass(format('%I.access_policy', s.name)) IS NOT NULL
            AND s.claim IS DISTINCT FROM 'preferred_username'
    ) THEN
        RETURN '{}'::jsonb;
    END IF;

    SELECT string_agg(
        format('SELECT %L AS schema_name, subject, unit_type, unit_id FROM %I.access_policy', s.name, s.name),
        ' UNION ALL '
    )
    INTO v_union
    FROM console.schemas AS s
    WHERE to_regclass(format('%I.access_policy', s.name)) IS NOT NULL;

    IF v_union IS NULL THEN
        RETURN '{}'::jsonb;
    END IF;

    EXECUTE format(
        $query$
        SELECT coalesce(jsonb_object_agg(subject, scope), '{}'::jsonb)
        FROM (
            SELECT
                subject,
                md5(string_agg(
                    schema_name || '|' || coalesce(unit_type, '') || '|' || coalesce(unit_id, ''),
                    E'\n' ORDER BY schema_name COLLATE "C", unit_type COLLATE "C", unit_id COLLATE "C"
                )) AS scope
            FROM (%s) AS grants
            WHERE subject IS NOT NULL
            GROUP BY subject
        ) AS scopes
        $query$,
        v_union
    ) INTO v_result;

    RETURN v_result;
END
$$;
-- +goose StatementEnd
