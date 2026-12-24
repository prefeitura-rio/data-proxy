-- +goose Up
-- squawk-ignore-file ban-set-schema, renaming-object
-- Empties data_proxy of everything that the pg_data_proxy extension does not call by name.
-- The two redirects to the postgrest schema go, and every other function moves to the schema of
-- its subject. The tables meta, backends and state stay, because the extension reads them.

ALTER FUNCTION data_proxy.serve_schemas(text, text)
    SET SCHEMA postgrest;
ALTER FUNCTION postgrest.serve_schemas(text, text)
    RENAME TO serve;
ALTER FUNCTION data_proxy.wait_for_standbys(interval)
    SET SCHEMA postgrest;
ALTER FUNCTION data_proxy.proxy_config()
    SET SCHEMA schemas;
ALTER FUNCTION schemas.proxy_config()
    RENAME TO proxy;
ALTER FUNCTION data_proxy.scopes()
    SET SCHEMA schemas;
ALTER FUNCTION data_proxy.catalog_path(text)
    SET SCHEMA schemas;
ALTER FUNCTION data_proxy.capture_change()
    SET SCHEMA config;
ALTER FUNCTION data_proxy.create_schema(text, text)
    SET SCHEMA schemas;
ALTER FUNCTION schemas.create_schema(text, text)
    RENAME TO add;
ALTER FUNCTION data_proxy.remove_schema(text)
    SET SCHEMA schemas;
ALTER FUNCTION schemas.remove_schema(text)
    RENAME TO remove;
ALTER FUNCTION data_proxy.provision_plan(text)
    SET SCHEMA schemas;
ALTER FUNCTION schemas.provision_plan(text)
    RENAME TO plan;
ALTER PROCEDURE data_proxy.cleanup_stale_objects(jsonb, text)
    SET SCHEMA schemas;
ALTER PROCEDURE schemas.cleanup_stale_objects(jsonb, text)
    RENAME TO cleanup;
ALTER FUNCTION data_proxy.read_state(text)
    SET SCHEMA syncs;
ALTER FUNCTION data_proxy.write_state(text, jsonb)
    SET SCHEMA syncs;
ALTER FUNCTION data_proxy.delete_removed_state(jsonb)
    SET SCHEMA syncs;
ALTER PROCEDURE data_proxy.prune_workflows(interval)
    SET SCHEMA syncs;
ALTER PROCEDURE data_proxy.recover_orphaned_workflows(jsonb, interval, text)
    SET SCHEMA syncs;

-- squawk-ignore ban-drop-function
DROP FUNCTION data_proxy.pre_request();

-- squawk-ignore ban-drop-function
DROP FUNCTION data_proxy.reload_postgrest();

-- config.current runs schemas.proxy for the anonymous role, which reads the proxy view.
-- +goose ENVSUB ON
GRANT USAGE ON SCHEMA schemas TO "${AUTH_ANON_ROLE}";
-- +goose ENVSUB OFF

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION config.current(query jsonb DEFAULT '{}'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
DECLARE
    document jsonb;
    view_name text := coalesce(query ->> 'view', 'full');
BEGIN
    IF query IS NULL OR jsonb_typeof(query) <> 'object' THEN
        RAISE EXCEPTION 'The configuration query must be an object'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF EXISTS (
        SELECT
        FROM
            jsonb_each(query) AS q
        WHERE
            q.key NOT IN ('view', 'project', 'schema')
            OR jsonb_typeof(q.value) <> 'string')
        OR view_name NOT IN ('full', 'proxy') THEN
        RAISE EXCEPTION 'The configuration query has an unknown field or value'
        USING ERRCODE = 'invalid_parameter_value';
END IF;
    IF view_name = 'proxy' THEN
        IF query - 'view' <> '{}'::jsonb THEN
            RAISE EXCEPTION 'The proxy view does not accept project or schema filters'
                USING ERRCODE = 'invalid_parameter_value';
        END IF;
        RETURN schemas.proxy();
    END IF;
    IF CURRENT_USER <>(
        SELECT
            pg_get_userbyid(relowner)
        FROM
            pg_class
        WHERE
            oid = 'config.projects'::regclass) AND NOT rbac.can('read_config') THEN
        RAISE EXCEPTION 'The token lacks the read_config permission'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    document := schemas.export();
    IF NOT (query ? 'project' OR query ? 'schema') THEN
        RETURN document;
    END IF;
    RETURN jsonb_build_object('projects', coalesce((
            SELECT
                jsonb_object_agg(p.key, jsonb_build_object('schemas', s.schemas))
            FROM jsonb_each(document -> 'projects') AS p
        CROSS JOIN LATERAL (
            SELECT
                coalesce(jsonb_object_agg(k.key, k.value), '{}'::jsonb) AS schemas FROM jsonb_each(p.value -> 'schemas') AS k
            WHERE
                NOT query ? 'schema'
                OR k.key = query ->> 'schema') AS s
            WHERE (NOT query ? 'project'
                OR p.key = query ->> 'project')
            AND (NOT query ? 'schema'
                OR s.schemas <> '{}'::jsonb)), '{}'::jsonb));
END
$function$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION schemas.proxy()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
    WITH members AS (
        SELECT
            schema,
            jsonb_agg(
                jsonb_strip_nulls(jsonb_build_object('name', name, 'cache_ttl', cache_ttl))
                ORDER BY name
            ) AS tables
        FROM config.tables
        GROUP BY schema
    ),

    document AS (
        SELECT jsonb_build_object(
            'revision', (SELECT value FROM rbac.revision),
            'schemas',
            coalesce(
                jsonb_object_agg(
                    s.name, jsonb_build_object('tables', coalesce(m.tables, '[]'::jsonb))
                ),
                '{}'::jsonb
            )
        ) AS body
        FROM config.schemas AS s
        LEFT JOIN members AS m ON s.name = m.schema
    )

    SELECT CASE
        WHEN scopes.value = '{}'::jsonb THEN document.body
        ELSE document.body || jsonb_build_object('scopes', scopes.value)
    END
    FROM document
    CROSS JOIN (SELECT schemas.scopes() AS value) AS scopes
$function$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION postgrest.reload()
 RETURNS void
 LANGUAGE plpgsql
AS $function$
BEGIN
    PERFORM postgrest.wait_for_standbys();
    PERFORM pg_notify('pgrst', 'reload schema');
END;
$function$;
-- +goose StatementEnd

-- +goose Down
-- The two redirects return, and every moved function goes back to data_proxy.
-- +goose StatementBegin
CREATE FUNCTION data_proxy.pre_request()
    RETURNS void
    LANGUAGE sql
    AS $function$ SELECT postgrest.pre_request() $function$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE FUNCTION data_proxy.reload_postgrest()
    RETURNS void
    LANGUAGE sql
    AS $function$ SELECT postgrest.reload() $function$;
-- +goose StatementEnd

ALTER PROCEDURE syncs.recover_orphaned_workflows(jsonb, interval, text)
    SET SCHEMA data_proxy;
ALTER PROCEDURE syncs.prune_workflows(interval)
    SET SCHEMA data_proxy;
ALTER FUNCTION syncs.delete_removed_state(jsonb)
    SET SCHEMA data_proxy;
ALTER FUNCTION syncs.write_state(text, jsonb)
    SET SCHEMA data_proxy;
ALTER FUNCTION syncs.read_state(text)
    SET SCHEMA data_proxy;
ALTER PROCEDURE schemas.cleanup(jsonb, text)
    RENAME TO cleanup_stale_objects;
ALTER PROCEDURE schemas.cleanup_stale_objects(jsonb, text)
    SET SCHEMA data_proxy;
ALTER FUNCTION schemas.plan(text)
    RENAME TO provision_plan;
ALTER FUNCTION schemas.provision_plan(text)
    SET SCHEMA data_proxy;
ALTER FUNCTION schemas.remove(text)
    RENAME TO remove_schema;
ALTER FUNCTION schemas.remove_schema(text)
    SET SCHEMA data_proxy;
ALTER FUNCTION schemas.add(text, text)
    RENAME TO create_schema;
ALTER FUNCTION schemas.create_schema(text, text)
    SET SCHEMA data_proxy;
ALTER FUNCTION config.capture_change()
    SET SCHEMA data_proxy;
ALTER FUNCTION schemas.catalog_path(text)
    SET SCHEMA data_proxy;
ALTER FUNCTION schemas.scopes()
    SET SCHEMA data_proxy;
ALTER FUNCTION schemas.proxy()
    RENAME TO proxy_config;
ALTER FUNCTION schemas.proxy_config()
    SET SCHEMA data_proxy;
ALTER FUNCTION postgrest.wait_for_standbys(interval)
    SET SCHEMA data_proxy;
ALTER FUNCTION postgrest.serve(text, text)
    RENAME TO serve_schemas;
ALTER FUNCTION postgrest.serve_schemas(text, text)
    SET SCHEMA data_proxy;

-- +goose ENVSUB ON
REVOKE USAGE ON SCHEMA schemas FROM "${AUTH_ANON_ROLE}";
-- +goose ENVSUB OFF

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION config.current(query jsonb DEFAULT '{}'::jsonb)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
DECLARE
    document jsonb;
    view_name text := coalesce(query ->> 'view', 'full');
BEGIN
    IF query IS NULL OR jsonb_typeof(query) <> 'object' THEN
        RAISE EXCEPTION 'The configuration query must be an object'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF EXISTS (
        SELECT
        FROM
            jsonb_each(query) AS q
        WHERE
            q.key NOT IN ('view', 'project', 'schema')
            OR jsonb_typeof(q.value) <> 'string')
        OR view_name NOT IN ('full', 'proxy') THEN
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
    IF CURRENT_USER <>(
        SELECT
            pg_get_userbyid(relowner)
        FROM
            pg_class
        WHERE
            oid = 'config.projects'::regclass) AND NOT rbac.can('read_config') THEN
        RAISE EXCEPTION 'The token lacks the read_config permission'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    document := schemas.export();
    IF NOT (query ? 'project' OR query ? 'schema') THEN
        RETURN document;
    END IF;
    RETURN jsonb_build_object('projects', coalesce((
            SELECT
                jsonb_object_agg(p.key, jsonb_build_object('schemas', s.schemas))
            FROM jsonb_each(document -> 'projects') AS p
        CROSS JOIN LATERAL (
            SELECT
                coalesce(jsonb_object_agg(k.key, k.value), '{}'::jsonb) AS schemas FROM jsonb_each(p.value -> 'schemas') AS k
            WHERE
                NOT query ? 'schema'
                OR k.key = query ->> 'schema') AS s
            WHERE (NOT query ? 'project'
                OR p.key = query ->> 'project')
            AND (NOT query ? 'schema'
                OR s.schemas <> '{}'::jsonb)), '{}'::jsonb));
END
$function$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.proxy_config()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
    WITH members AS (
        SELECT
            schema,
            jsonb_agg(
                jsonb_strip_nulls(jsonb_build_object('name', name, 'cache_ttl', cache_ttl))
                ORDER BY name
            ) AS tables
        FROM config.tables
        GROUP BY schema
    ),

    document AS (
        SELECT jsonb_build_object(
            'revision', (SELECT value FROM rbac.revision),
            'schemas',
            coalesce(
                jsonb_object_agg(
                    s.name, jsonb_build_object('tables', coalesce(m.tables, '[]'::jsonb))
                ),
                '{}'::jsonb
            )
        ) AS body
        FROM config.schemas AS s
        LEFT JOIN members AS m ON s.name = m.schema
    )

    SELECT CASE
        WHEN scopes.value = '{}'::jsonb THEN document.body
        ELSE document.body || jsonb_build_object('scopes', scopes.value)
    END
    FROM document
    CROSS JOIN (SELECT data_proxy.scopes() AS value) AS scopes
$function$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION postgrest.reload()
 RETURNS void
 LANGUAGE plpgsql
AS $function$
BEGIN
    PERFORM data_proxy.wait_for_standbys();
    PERFORM pg_notify('pgrst', 'reload schema');
END;
$function$;
-- +goose StatementEnd
