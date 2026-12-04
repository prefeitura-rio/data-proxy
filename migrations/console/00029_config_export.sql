-- +goose Up
-- Expose scoped configuration exports and a restricted anonymous proxy projection
-- through config.config.

-- noqa: disable=CP02,LT05

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION config.config(query jsonb DEFAULT '{}'::jsonb)
RETURNS jsonb
LANGUAGE plpgsql
STABLE
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
DECLARE
    document jsonb;
    view_name text := coalesce(query ->> 'view', 'full');
BEGIN
    IF query IS NULL OR jsonb_typeof(query) <> 'object' THEN
        RAISE EXCEPTION 'The configuration query must be an object'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF EXISTS (
        SELECT FROM jsonb_each(query) AS q
        WHERE q.key NOT IN ('view', 'project', 'schema') OR jsonb_typeof(q.value) <> 'string'
    ) OR view_name NOT IN ('full', 'proxy') THEN
        RAISE EXCEPTION 'The configuration query has an unknown field or value'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF view_name = 'proxy' THEN
        IF query - 'view' <> '{}'::jsonb THEN
            RAISE EXCEPTION 'The proxy view does not accept project or schema filters'
                USING ERRCODE = 'invalid_parameter_value';
        END IF;
        RETURN data_proxy.proxy_config();
    END IF;
    IF current_user <> (
        SELECT pg_get_userbyid(relowner) FROM pg_class WHERE oid = 'config.projects'::regclass
    ) AND NOT rbac.can('read_config') THEN
        RAISE EXCEPTION 'The token lacks the read_config permission'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    document := data_proxy.export_config();
    IF NOT (query ? 'project' OR query ? 'schema') THEN
        RETURN document;
    END IF;
    RETURN jsonb_build_object('projects', coalesce((
        SELECT jsonb_object_agg(p.key, jsonb_build_object('schemas', s.schemas))
        FROM jsonb_each(document -> 'projects') AS p
        CROSS JOIN LATERAL (
            SELECT coalesce(jsonb_object_agg(k.key, k.value), '{}'::jsonb) AS schemas
            FROM jsonb_each(p.value -> 'schemas') AS k
            WHERE NOT query ? 'schema' OR k.key = query ->> 'schema'
        ) AS s
        WHERE (NOT query ? 'project' OR p.key = query ->> 'project')
            AND (NOT query ? 'schema' OR s.schemas <> '{}'::jsonb)
    ), '{}'::jsonb));
END
$$;
-- +goose StatementEnd

-- noqa: disable=RF05
-- +goose ENVSUB ON
REVOKE ALL ON FUNCTION config.config(query jsonb) FROM PUBLIC, "${AUTH_USER_ROLE}", "${AUTH_ANON_ROLE}";
GRANT EXECUTE ON FUNCTION config.config(query jsonb) TO "${AUTH_USER_ROLE}";
GRANT EXECUTE ON FUNCTION config.config(query jsonb) TO "${AUTH_ANON_ROLE}";

-- +goose ENVSUB OFF
-- noqa: enable=RF05

-- +goose Down
DROP FUNCTION config.config(query jsonb);
