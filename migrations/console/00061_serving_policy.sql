-- +goose Up
-- Validate routed schema context before shared serving RPCs execute.
-- +goose StatementBegin
CREATE FUNCTION data_proxy.rpc_schema(p_permission text DEFAULT NULL)
    RETURNS text
    LANGUAGE plpgsql
    STABLE
    SET search_path = pg_catalog, pg_temp
    AS $$
DECLARE
    selected text;
BEGIN
    selected := nullif(current_setting('request.headers', TRUE), '')::jsonb ->> 'x-data-proxy-schema';
    IF selected IS NULL OR NOT rbac.reaches(selected) THEN
        RAISE EXCEPTION 'The token does not reach the requested schema'
            USING ERRCODE = 'PT403';
    END IF;
    IF p_permission IS NOT NULL AND NOT rbac.can(p_permission) THEN
        RAISE EXCEPTION 'The token lacks the requested permission'
            USING ERRCODE = 'insufficient_privilege';
    END IF;
    RETURN selected;
END
$$;

-- +goose StatementEnd
COMMENT ON FUNCTION data_proxy.rpc_schema(text) IS
'Validate routed schema context and operation permission';

-- +goose ENVSUB ON
REVOKE ALL ON FUNCTION data_proxy.rpc_schema(text) FROM public, "${AUTH_USER_ROLE}";

-- +goose ENVSUB OFF
-- +goose Down

-- Rollback removes a branch-owned function or restores its previous name.
-- squawk-ignore ban-drop-function
DROP FUNCTION data_proxy.rpc_schema(text);
