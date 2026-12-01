-- +goose Up
-- noqa: disable=PRS,CP02,RF05
-- Consolidates configuration exports and imports under config.config. A JSON query
-- selects a full scoped export or the existing restricted proxy document. Only an
-- explicit proxy query permits anonymous reads. The old functions become private
-- HTTP helpers in data_proxy, which PostgREST does not serve.

ALTER FUNCTION config.config() RENAME TO proxy_config;
ALTER FUNCTION config.proxy_config() SET SCHEMA data_proxy;
ALTER FUNCTION config.sync_config() SET SCHEMA data_proxy;
ALTER FUNCTION config.export_config() SET SCHEMA data_proxy;
ALTER FUNCTION config.import_config(jsonb) SET SCHEMA data_proxy;

-- +goose StatementBegin
DO $rewrite$
DECLARE
    f record;
BEGIN
    FOR f IN
        SELECT p.oid FROM pg_proc AS p
        INNER JOIN pg_namespace AS n ON n.oid = p.pronamespace
        WHERE n.nspname IN ('config', 'console', 'data_proxy')
            AND p.prokind = 'f'
            AND p.prosrc ~ 'config\.(sync_config|export_config|import_config)\y'
    LOOP
        EXECUTE regexp_replace(
            pg_get_functiondef(f.oid),
            'config\.(sync_config|export_config|import_config)\y',
            'data_proxy.\1', 'g'
        );
    END LOOP;
END
$rewrite$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE FUNCTION config.config(query jsonb DEFAULT '{}'::jsonb) RETURNS jsonb
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp AS $$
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

-- +goose StatementBegin
CREATE FUNCTION config.config(document jsonb, query jsonb DEFAULT '{}'::jsonb)
RETURNS void
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF query IS DISTINCT FROM '{}'::jsonb THEN
        RAISE EXCEPTION 'A configuration import does not accept a query'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF document IS NULL OR jsonb_typeof(document) <> 'object' THEN
        RAISE EXCEPTION 'The configuration document must be an object'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF EXISTS (
        SELECT FROM jsonb_object_keys(document) AS k
        WHERE k NOT IN ('projects', 'schemas')
    ) THEN
        RAISE EXCEPTION 'The configuration document has an unknown field'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    PERFORM data_proxy.import_config(document);
END
$$;
-- +goose StatementEnd

REVOKE ALL ON FUNCTION config.config(jsonb), config.config(jsonb, jsonb) FROM PUBLIC;
-- +goose ENVSUB ON
GRANT EXECUTE ON FUNCTION config.config(jsonb) TO "${AUTH_ANON_ROLE}";
GRANT EXECUTE ON FUNCTION config.config(jsonb), config.config(jsonb, jsonb)
TO "${AUTH_USER_ROLE}";
-- +goose ENVSUB OFF

-- Preview uses the same validation as an import, inside its existing rollback block.
-- +goose StatementBegin
DO $preview$
BEGIN
    EXECUTE replace(pg_get_functiondef('config.import_preview(jsonb)'::regprocedure),
        'data_proxy.import_config(document)', 'config.config(document => document)');
END
$preview$;
-- +goose StatementEnd

-- +goose Down
-- noqa: disable=PRS,CP02,RF05
DROP FUNCTION config.config(jsonb, jsonb);
DROP FUNCTION config.config(jsonb);
ALTER FUNCTION data_proxy.import_config(jsonb) SET SCHEMA config;
ALTER FUNCTION data_proxy.export_config() SET SCHEMA config;
ALTER FUNCTION data_proxy.sync_config() SET SCHEMA config;
ALTER FUNCTION data_proxy.proxy_config() SET SCHEMA config;
ALTER FUNCTION config.proxy_config() RENAME TO config;

-- +goose StatementBegin
DO $rewrite$
DECLARE
    f record;
BEGIN
    EXECUTE replace(pg_get_functiondef('config.import_preview(jsonb)'::regprocedure),
        'config.config(document => document)', 'data_proxy.import_config(document)');
    FOR f IN
        SELECT p.oid FROM pg_proc AS p
        INNER JOIN pg_namespace AS n ON n.oid = p.pronamespace
        WHERE n.nspname IN ('config', 'console', 'data_proxy')
            AND p.prokind = 'f'
            AND p.prosrc ~ 'data_proxy\.(sync_config|export_config|import_config)\y'
            AND NOT (n.nspname = 'config' AND p.proname = 'config')
    LOOP
        EXECUTE regexp_replace(pg_get_functiondef(f.oid),
            'data_proxy\.(sync_config|export_config|import_config)\y', 'config.\1', 'g');
    END LOOP;
END
$rewrite$;
-- +goose StatementEnd
