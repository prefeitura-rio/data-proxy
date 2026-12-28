-- +goose Up
-- Separate schema document operations from the public configuration RPC.
CREATE SCHEMA schemas;

COMMENT ON SCHEMA schemas IS
'Schema configuration document import and export
The whole-document import and export of the configuration. config.current calls it. No HTTP route.';

-- +goose ENVSUB ON
GRANT USAGE ON SCHEMA schemas TO "${AUTH_USER_ROLE}";

-- +goose ENVSUB OFF

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION data_proxy.import_config(document jsonb) SET SCHEMA schemas;

-- The same release updates callers while PostgreSQL preserves object identity.
-- squawk-ignore renaming-object
ALTER FUNCTION schemas.import_config(document jsonb) RENAME TO import;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION data_proxy.import_schemas(document jsonb) SET SCHEMA schemas;

-- The same release updates callers while PostgreSQL preserves object identity.
-- squawk-ignore renaming-object
ALTER FUNCTION schemas.import_schemas(document jsonb) RENAME TO parse;

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION schemas.parse(document jsonb)
RETURNS TABLE (project text, short_name text, name text, body jsonb)
LANGUAGE plpgsql
IMMUTABLE
AS $function$
BEGIN
    IF jsonb_typeof(document -> 'projects') IS DISTINCT FROM 'object'
        OR EXISTS (SELECT FROM jsonb_object_keys(document) AS k WHERE k <> 'projects') THEN
        RAISE EXCEPTION 'The configuration document requires a projects object'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF EXISTS (
        SELECT FROM jsonb_each(document -> 'projects') AS p
        WHERE jsonb_typeof(p.value -> 'schemas') IS DISTINCT FROM 'object'
    ) THEN
        RAISE EXCEPTION 'Each project requires a schemas object'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    RETURN QUERY
    SELECT p.key, s.key, p.key || '__' || s.key, s.value
    FROM jsonb_each(document -> 'projects') AS p
    CROSS JOIN LATERAL jsonb_each(p.value -> 'schemas') AS s;
END
$function$;
-- +goose StatementEnd


-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION data_proxy.rename_schemas(p_forward boolean) SET SCHEMA schemas;

-- The same release updates callers while PostgreSQL preserves object identity.
-- squawk-ignore renaming-object
ALTER FUNCTION schemas.rename_schemas(p_forward boolean) RENAME TO rename;

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION schemas.export()
    RETURNS jsonb
    LANGUAGE sql
    STABLE
    AS $function$
    WITH grouped AS(
        SELECT
            w.*
        FROM
            rls.groups() AS w
        WHERE
            EXISTS(
                SELECT
                FROM
                    config.tables AS t
                WHERE
                    t.name = w.table_name)
),
rules AS(
    SELECT
        table_name,
        jsonb_agg(grp ORDER BY sort_order) AS rls
    FROM
        grouped
    GROUP BY
        table_name
),
table_list AS(
    SELECT
        t.schema,
        jsonb_agg(jsonb_build_object('name', t.name, 'strategy', t.strategy, 'n', t.n, 'fallback', nullif(t.fallback, FALSE), 'cache_ttl', t.cache_ttl, 'rls', r.rls, 'ducklake', nullif(jsonb_strip_nulls(jsonb_build_object('partitioning', t.partitioning, 'sort', to_jsonb(t.sort))), '{}'))
        ORDER BY t.name) AS tables
    FROM
        config.tables AS t
        LEFT JOIN rules AS r ON t.name = r.table_name
    GROUP BY
        t.schema
),
flat AS(
    SELECT
        s.name,
        jsonb_strip_nulls(jsonb_build_object('connection', s.connection, 'claim', s.claim, 'ducklake', nullif(jsonb_strip_nulls(jsonb_build_object('encrypted', nullif(s.encrypted, FALSE))), '{}'), 'tables', coalesce(l.tables, '[]'::jsonb))) AS body
    FROM
        config.schemas AS s
        LEFT JOIN table_list AS l ON s.name = l.schema
),
members AS(
    SELECT
        s.project,
        jsonb_object_agg(s.short_name, f.body) AS schemas
    FROM
        config.schemas AS s
        INNER JOIN flat AS f ON s.name = f.name
    GROUP BY
        s.project)
    SELECT
        jsonb_build_object('projects', coalesce(jsonb_object_agg(p.name, jsonb_build_object('schemas', coalesce(m.schemas, '{}'::jsonb))), '{}'::jsonb))
    FROM
        config.projects AS p
    LEFT JOIN members AS m ON p.name = m.project
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION schemas.import(document jsonb)
    RETURNS void
    LANGUAGE plpgsql
    AS $function$
BEGIN
    IF document IS NULL OR jsonb_typeof(document) <> 'object' THEN
        RAISE EXCEPTION 'The configuration document must be an object'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF EXISTS(
        SELECT
        FROM
            jsonb_object_keys(document) AS k
        WHERE
            k <> 'projects') THEN
    RAISE EXCEPTION 'The configuration document has an unknown field'
        USING ERRCODE = 'invalid_parameter_value';
END IF;
    IF NOT rbac.can('import_config') THEN
        RAISE EXCEPTION 'The token lacks the import_config permission'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    IF EXISTS (
        SELECT FROM schemas.parse(document) AS s
        WHERE jsonb_typeof(s.body) IS DISTINCT FROM 'object'
            OR jsonb_typeof(s.body -> 'connection') IS DISTINCT FROM 'string'
            OR s.body ->> 'connection' = ''
            OR s.body ? 'source'
            OR s.body ? 'settings'
    ) THEN
        RAISE EXCEPTION 'Each schema requires a non-empty connection and does not accept source or settings'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;

INSERT INTO config.projects(name)
SELECT
    p.key
FROM
    jsonb_each(coalesce(document -> 'projects', '{}'::jsonb)) AS p
WHERE
    p.key <> 'default'
    AND NOT EXISTS(
        SELECT
        FROM
            config.projects AS c
        WHERE
            c.name = p.key);

INSERT INTO config.schemas(project, short_name, connection, claim, encrypted)
SELECT
    s.project,
    s.short_name,
    s.body ->> 'connection',
    s.body ->> 'claim',
    coalesce((s.body #>> '{ducklake,encrypted}')::boolean, FALSE)
FROM
    schemas.parse(document) AS s
ON CONFLICT(name)
    DO UPDATE SET
        connection = excluded.connection,
        claim = excluded.claim,
        encrypted = excluded.encrypted;

INSERT INTO config.tables(name, schema, strategy, n, fallback, cache_ttl, partitioning, sort)
SELECT
    t.name,
    s.name,
    coalesce(t.strategy, 'full'),
    t.n,
    coalesce(t.fallback, FALSE),
    t.cache_ttl,
    t.ducklake -> 'partitioning',
    nullif(ARRAY(
            SELECT
                jsonb_array_elements_text(t.ducklake -> 'sort')), '{}')
FROM
    schemas.parse(document) AS s
    CROSS JOIN LATERAL jsonb_to_recordset(s.body -> 'tables') AS t(name text,
        strategy text,
        n integer,
        fallback boolean,
        cache_ttl integer,
        ducklake jsonb)
ON CONFLICT(name)
    DO UPDATE SET
        strategy = excluded.strategy,
        n = excluded.n,
        fallback = excluded.fallback,
        cache_ttl = excluded.cache_ttl,
        partitioning = excluded.partitioning,
        sort = excluded.sort;

    PERFORM
        rls.write(t.name, coalesce(t.rls, '[]'::jsonb))
    FROM
        schemas.parse(document) AS s
    CROSS JOIN LATERAL jsonb_to_recordset(s.body -> 'tables') AS t(name text,
        rls jsonb);
END
$function$;

-- +goose StatementEnd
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
CREATE OR REPLACE FUNCTION config.current(document jsonb, preview boolean DEFAULT FALSE)
    RETURNS jsonb
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $function$
DECLARE
    previous_capture text := current_setting('config.capture', TRUE);
    changes jsonb;
BEGIN
    IF preview IS NULL THEN
        RAISE EXCEPTION 'Preview must be true or false'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    PERFORM
        set_config('config.capture', '[]', TRUE);
    BEGIN
        PERFORM
            schemas.import(document);
        WITH changed AS (
            SELECT
                h.object,
                h.schema_name,
                h.key,
                h.action,
                h.old_row,
                h.new_row
            FROM
                config.audit AS h
            WHERE
                h.id IN (
                    SELECT
                        value::bigint
                    FROM
                        jsonb_array_elements_text(current_setting('config.capture')::jsonb))
),
plain AS (
    SELECT
        c.object,
        c.schema_name,
        c.key,
        CASE WHEN c.action = 'update'
            AND (c.old_row - 'updated_at' - 'updated_by') =(c.new_row - 'updated_at' - 'updated_by') THEN
            'unchanged'
        ELSE
            c.action
        END AS action
    FROM
        changed AS c
    WHERE
        c.object <> 'rls'
),
rules AS (
    SELECT
        c.object,
        c.schema_name,
        c.key,
        CASE WHEN bool_or(c.action = 'delete')
            AND bool_or(c.action = 'insert') THEN
            CASE WHEN max(c.old_row ->> 'attribute') FILTER (WHERE c.action = 'delete') IS NOT DISTINCT FROM max(c.new_row ->> 'attribute') FILTER (WHERE c.action = 'insert') THEN
                'unchanged'
            ELSE
                'update'
            END
        WHEN bool_or(c.action = 'insert') THEN
            'insert'
        ELSE
            'delete'
        END AS action
    FROM
        changed AS c
    WHERE
        c.object = 'rls'
    GROUP BY
        c.object,
        c.schema_name,
        c.key)
    SELECT
        coalesce(jsonb_agg(to_jsonb(c)
            ORDER BY c.schema_name, c.object, c.key), '[]'::jsonb)
    INTO
        changes
    FROM (
        SELECT
            *
        FROM
            plain
        UNION ALL
        SELECT
            *
        FROM
            rules) AS c;
        IF preview THEN
            RAISE EXCEPTION 'The preview rolls the import back'
                USING ERRCODE = 'PV001';
        END IF;
    EXCEPTION
        WHEN SQLSTATE 'PV001' THEN
            NULL;
    END;
    PERFORM
        set_config('config.capture', coalesce(previous_capture, ''), TRUE);
        RETURN jsonb_build_object('preview', preview, 'changes', changes);
END
$function$;

-- +goose StatementEnd

-- The release removes an obsolete private interface or replaces its signature.
-- squawk-ignore ban-drop-function
DROP FUNCTION data_proxy.export_config();

-- The release removes an obsolete private interface or replaces its signature.
-- squawk-ignore ban-drop-function
DROP FUNCTION data_proxy.sync_config();

REVOKE ALL ON FUNCTION schemas.export() FROM public;

-- +goose ENVSUB ON
GRANT EXECUTE ON FUNCTION schemas.export() TO "${AUTH_USER_ROLE}";

-- +goose ENVSUB OFF
ALTER TABLE config.projects
    -- The same transaction replaces the validation constraint.
    -- squawk-ignore ban-drop-constraint,prefer-robust-stmts
    DROP CONSTRAINT projects_reserved_name;

ALTER TABLE config.projects
    -- Configuration tables are small and require immediate validation.
    -- squawk-ignore constraint-missing-not-valid
    ADD CONSTRAINT projects_reserved_name CHECK (name NOT IN ('config', 'schemas'));

COMMENT ON FUNCTION schemas.export() IS
'Export the configuration as one document grouped by project
Table row policies limit the rows. config.current checks the token before it calls this.';

COMMENT ON FUNCTION schemas.import(jsonb) IS
'Import a configuration document
Checks the import_config permission.';

COMMENT ON FUNCTION schemas.parse(jsonb) IS
'Parse schema and table configuration rows
Read a configuration document into the rows of its schemas and tables';

COMMENT ON FUNCTION schemas.rename(boolean) IS
'Rename the physical schemas of the configuration, forward or back';

-- +goose Down
ALTER TABLE config.projects
    -- The same transaction replaces the validation constraint.
    -- squawk-ignore ban-drop-constraint,prefer-robust-stmts
    DROP CONSTRAINT projects_reserved_name;

ALTER TABLE config.projects
    -- Configuration tables are small and require immediate validation.
    -- squawk-ignore constraint-missing-not-valid
    ADD CONSTRAINT projects_reserved_name CHECK (name <> 'config');

-- The same release updates callers while PostgreSQL preserves object identity.
-- squawk-ignore renaming-object
ALTER FUNCTION schemas.rename(p_forward boolean) RENAME TO rename_schemas;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION schemas.rename_schemas(p_forward boolean) SET SCHEMA data_proxy;

-- The same release updates callers while PostgreSQL preserves object identity.
-- squawk-ignore renaming-object
ALTER FUNCTION schemas.parse(document jsonb) RENAME TO import_schemas;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION schemas.import_schemas(document jsonb) SET SCHEMA data_proxy;

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.import_schemas(document jsonb)
RETURNS TABLE (project text, short_name text, name text, body jsonb)
LANGUAGE sql
IMMUTABLE
AS $$
    SELECT i.project, i.short_name, i.project || '__' || i.short_name, i.body
    FROM (
        SELECT
            CASE WHEN strpos(s.key, '__') > 0 THEN split_part(s.key, '__', 1) ELSE 'default' END AS project,
            CASE WHEN strpos(s.key, '__') > 0 THEN substr(s.key, strpos(s.key, '__') + 2) ELSE s.key END AS short_name,
            s.value AS body
        FROM jsonb_each(coalesce(document -> 'schemas', '{}'::jsonb)) AS s
        UNION ALL
        SELECT p.key, s.key, s.value
        FROM jsonb_each(coalesce(document -> 'projects', '{}'::jsonb)) AS p
        CROSS JOIN LATERAL jsonb_each(coalesce(p.value -> 'schemas', '{}'::jsonb)) AS s
    ) AS i
$$;
-- +goose StatementEnd


-- The same release updates callers while PostgreSQL preserves object identity.
-- squawk-ignore renaming-object
ALTER FUNCTION schemas.import(document jsonb) RENAME TO import_config;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION schemas.import_config(document jsonb) SET SCHEMA data_proxy;

-- Rollback removes a branch-owned function or restores its previous name.
-- squawk-ignore ban-drop-function
DROP FUNCTION schemas.export();

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.sync_config()
    RETURNS jsonb
    LANGUAGE sql
    STABLE
    AS $function$
    WITH grouped AS(
        SELECT
            w.*
        FROM
            rls.groups() AS w
        WHERE
            EXISTS(
                SELECT
                FROM
                    config.tables AS t
                WHERE
                    t.name = w.table_name)
),
rules AS(
    SELECT
        table_name,
        jsonb_agg(grp ORDER BY sort_order) AS rls
    FROM
        grouped
    GROUP BY
        table_name
),
members AS(
    SELECT
        t.schema,
        jsonb_agg(jsonb_build_object('name', t.name, 'strategy', t.strategy, 'n', t.n, 'fallback', nullif(t.fallback, FALSE), 'cache_ttl', t.cache_ttl, 'rls', r.rls, 'ducklake', nullif(jsonb_strip_nulls(jsonb_build_object('partitioning', t.partitioning, 'sort', to_jsonb(t.sort))), '{}'))
        ORDER BY t.name) AS tables
    FROM
        config.tables AS t
        LEFT JOIN rules AS r ON t.name = r.table_name
    GROUP BY
        t.schema)
    SELECT
        jsonb_build_object('schemas', coalesce(jsonb_object_agg(s.name, jsonb_strip_nulls(jsonb_build_object('connection', s.connection, 'claim', s.claim, 'ducklake', nullif(jsonb_strip_nulls(jsonb_build_object('encrypted', nullif(s.encrypted, FALSE))), '{}'), 'tables', coalesce(m.tables, '[]'::jsonb)))), '{}'::jsonb))
    FROM
        config.schemas AS s
    LEFT JOIN members AS m ON s.name = m.schema
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.export_config()
    RETURNS jsonb
    LANGUAGE sql
    STABLE
    AS $function$
    WITH flat AS(
        SELECT
            data_proxy.sync_config() -> 'schemas' AS schemas
),
members AS(
    SELECT
        s.project,
        jsonb_object_agg(s.short_name, f.schemas -> s.name) AS schemas
    FROM
        config.schemas AS s
        CROSS JOIN flat AS f
    GROUP BY
        s.project)
    SELECT
        jsonb_build_object('projects', coalesce(jsonb_object_agg(p.name, jsonb_build_object('schemas', coalesce(m.schemas, '{}'::jsonb))), '{}'::jsonb))
    FROM
        config.projects AS p
    LEFT JOIN members AS m ON p.name = m.project
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.import_config(document jsonb)
    RETURNS void
    LANGUAGE plpgsql
    AS $function$
BEGIN
    IF document IS NULL OR jsonb_typeof(document) <> 'object' THEN
        RAISE EXCEPTION 'The configuration document must be an object'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF EXISTS(
        SELECT
        FROM
            jsonb_object_keys(document) AS k
        WHERE
            k NOT IN('projects', 'schemas')) THEN
    RAISE EXCEPTION 'The configuration document has an unknown field'
        USING ERRCODE = 'invalid_parameter_value';
END IF;
    IF NOT rbac.can('import_config') THEN
        RAISE EXCEPTION 'The token lacks the import_config permission'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    IF EXISTS (
        SELECT FROM data_proxy.import_schemas(document) AS s
        WHERE jsonb_typeof(s.body) IS DISTINCT FROM 'object'
            OR jsonb_typeof(s.body -> 'connection') IS DISTINCT FROM 'string'
            OR s.body ->> 'connection' = ''
            OR s.body ? 'source'
            OR s.body ? 'settings'
    ) THEN
        RAISE EXCEPTION 'Each schema requires a non-empty connection and does not accept source or settings'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;

INSERT INTO config.projects(name)
SELECT
    p.key
FROM
    jsonb_each(coalesce(document -> 'projects', '{}'::jsonb)) AS p
WHERE
    p.key <> 'default'
    AND NOT EXISTS(
        SELECT
        FROM
            config.projects AS c
        WHERE
            c.name = p.key);

INSERT INTO config.schemas(project, short_name, connection, claim, encrypted)
SELECT
    s.project,
    s.short_name,
    s.body ->> 'connection',
    s.body ->> 'claim',
    coalesce((s.body #>> '{ducklake,encrypted}')::boolean, FALSE)
FROM
    data_proxy.import_schemas(document) AS s
ON CONFLICT(name)
    DO UPDATE SET
        connection = excluded.connection,
        claim = excluded.claim,
        encrypted = excluded.encrypted;

INSERT INTO config.tables(name, schema, strategy, n, fallback, cache_ttl, partitioning, sort)
SELECT
    t.name,
    s.name,
    coalesce(t.strategy, 'full'),
    t.n,
    coalesce(t.fallback, FALSE),
    t.cache_ttl,
    t.ducklake -> 'partitioning',
    nullif(ARRAY(
            SELECT
                jsonb_array_elements_text(t.ducklake -> 'sort')), '{}')
FROM
    data_proxy.import_schemas(document) AS s
    CROSS JOIN LATERAL jsonb_to_recordset(s.body -> 'tables') AS t(name text,
        strategy text,
        n integer,
        fallback boolean,
        cache_ttl integer,
        ducklake jsonb)
ON CONFLICT(name)
    DO UPDATE SET
        strategy = excluded.strategy,
        n = excluded.n,
        fallback = excluded.fallback,
        cache_ttl = excluded.cache_ttl,
        partitioning = excluded.partitioning,
        sort = excluded.sort;

    PERFORM
        rls.write(t.name, coalesce(t.rls, '[]'::jsonb))
    FROM
        data_proxy.import_schemas(document) AS s
    CROSS JOIN LATERAL jsonb_to_recordset(s.body -> 'tables') AS t(name text,
        rls jsonb);
END
$function$;

-- +goose StatementEnd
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

    document := data_proxy.export_config();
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
CREATE OR REPLACE FUNCTION config.current(document jsonb, preview boolean DEFAULT FALSE)
    RETURNS jsonb
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $function$
DECLARE
    previous_capture text := current_setting('config.capture', TRUE);
    changes jsonb;
BEGIN
    IF preview IS NULL THEN
        RAISE EXCEPTION 'Preview must be true or false'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    PERFORM
        set_config('config.capture', '[]', TRUE);
    BEGIN
        PERFORM
            data_proxy.import_config(document);
        WITH changed AS (
            SELECT
                h.object,
                h.schema_name,
                h.key,
                h.action,
                h.old_row,
                h.new_row
            FROM
                config.audit AS h
            WHERE
                h.id IN (
                    SELECT
                        value::bigint
                    FROM
                        jsonb_array_elements_text(current_setting('config.capture')::jsonb))
),
plain AS (
    SELECT
        c.object,
        c.schema_name,
        c.key,
        CASE WHEN c.action = 'update'
            AND (c.old_row - 'updated_at' - 'updated_by') =(c.new_row - 'updated_at' - 'updated_by') THEN
            'unchanged'
        ELSE
            c.action
        END AS action
    FROM
        changed AS c
    WHERE
        c.object <> 'rls'
),
rules AS (
    SELECT
        c.object,
        c.schema_name,
        c.key,
        CASE WHEN bool_or(c.action = 'delete')
            AND bool_or(c.action = 'insert') THEN
            CASE WHEN max(c.old_row ->> 'attribute') FILTER (WHERE c.action = 'delete') IS NOT DISTINCT FROM max(c.new_row ->> 'attribute') FILTER (WHERE c.action = 'insert') THEN
                'unchanged'
            ELSE
                'update'
            END
        WHEN bool_or(c.action = 'insert') THEN
            'insert'
        ELSE
            'delete'
        END AS action
    FROM
        changed AS c
    WHERE
        c.object = 'rls'
    GROUP BY
        c.object,
        c.schema_name,
        c.key)
    SELECT
        coalesce(jsonb_agg(to_jsonb(c)
            ORDER BY c.schema_name, c.object, c.key), '[]'::jsonb)
    INTO
        changes
    FROM (
        SELECT
            *
        FROM
            plain
        UNION ALL
        SELECT
            *
        FROM
            rules) AS c;
        IF preview THEN
            RAISE EXCEPTION 'The preview rolls the import back'
                USING ERRCODE = 'PV001';
        END IF;
    EXCEPTION
        WHEN SQLSTATE 'PV001' THEN
            NULL;
    END;
    PERFORM
        set_config('config.capture', coalesce(previous_capture, ''), TRUE);
        RETURN jsonb_build_object('preview', preview, 'changes', changes);
END
$function$;

-- +goose StatementEnd

-- Rollback removes the schema after returning or removing its objects.
-- squawk-ignore ban-drop-schema
DROP SCHEMA schemas;
