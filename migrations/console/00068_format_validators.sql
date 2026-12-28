-- +goose Up
-- Rewrite backend validators and configuration document functions.
-- Include declared unique keys in configuration imports and exports.

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION backends.valid_capabilities(document jsonb)
    RETURNS boolean
    LANGUAGE plpgsql
    IMMUTABLE
    SET search_path = pg_catalog, pg_temp
    AS $$
DECLARE
    kinds CONSTANT text[] := ARRAY[
        'bigint', 'boolean', 'uuid', 'date', 'timestamp', 'timestamptz', 'text', 'numeric'
    ];
    predicate_names CONSTANT text[] := ARRAY[
        'eq', 'neq', 'lt', 'lte', 'gt', 'gte', 'eq_any', 'neq_all', 'distinct',
        'is_null', 'is_not_null', 'like', 'ilike', 'is_true', 'is_false', 'is_unknown'
    ];
    category record;
    kind record;
    item jsonb;
    entry text;
BEGIN
    IF jsonb_typeof(document) IS DISTINCT FROM 'object' THEN
        RETURN FALSE;
    END IF;

    FOR category IN SELECT key, value FROM jsonb_each(document) LOOP
        CASE category.key
            WHEN 'limit' THEN
                IF jsonb_typeof(category.value) <> 'boolean' THEN
                    RETURN FALSE;
                END IF;

            WHEN 'aggregates' THEN
                IF jsonb_typeof(category.value) <> 'array' THEN
                    RETURN FALSE;
                END IF;
                FOR item IN SELECT value FROM jsonb_array_elements(category.value) LOOP
                    IF jsonb_typeof(item) <> 'string' OR item #>> '{}' !~ '^[a-z][a-z0-9_]*$' THEN
                        RETURN FALSE;
                    END IF;
                END LOOP;

            WHEN 'source_types', 'predicates', 'order' THEN
                IF jsonb_typeof(category.value) <> 'object' THEN
                    RETURN FALSE;
                END IF;
                FOR kind IN SELECT key, value FROM jsonb_each(category.value) LOOP
                    IF kind.key <> ALL (kinds) OR jsonb_typeof(kind.value) <> 'array' THEN
                        RETURN FALSE;
                    END IF;
                    FOR item IN SELECT value FROM jsonb_array_elements(kind.value) LOOP
                        IF jsonb_typeof(item) <> 'string' THEN
                            RETURN FALSE;
                        END IF;
                        entry := item #>> '{}';
                        IF category.key = 'order' AND entry NOT IN ('C', 'POSIX') THEN
                            RETURN FALSE;
                        ELSIF category.key = 'predicates' AND entry <> ALL (predicate_names) THEN
                            RETURN FALSE;
                        ELSIF category.key = 'source_types' THEN
                            -- A source type is a name. Only numeric may hold one {p} and one {s}.
                            IF entry = '' THEN
                                RETURN FALSE;
                            END IF;
                            IF entry ~ '[{}]' AND (
                                kind.key <> 'numeric'
                                OR regexp_count(entry, '\{p\}') <> 1
                                OR regexp_count(entry, '\{s\}') <> 1
                                OR replace(replace(entry, '{p}', ''), '{s}', '') ~ '[{}]'
                            ) THEN
                                RETURN FALSE;
                            END IF;
                        END IF;
                    END LOOP;
                END LOOP;

            ELSE
                RETURN FALSE;
        END CASE;
    END LOOP;

    RETURN TRUE;
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION backends.register(
    name text, handler regprocedure, protocol integer, capabilities jsonb, options jsonb
)
    RETURNS void
    LANGUAGE plpgsql
    SET search_path = pg_catalog, pg_temp
    AS $$
DECLARE
    implementation pg_proc;
    extension_owner oid;
BEGIN
    SELECT extowner INTO STRICT extension_owner
    FROM pg_extension
    WHERE extname = 'pg_data_proxy';

    SELECT * INTO implementation
    FROM pg_proc
    WHERE oid = handler;

    IF
        -- The registration: a name that is not reserved, protocol 1, and declared options.
        name IS NULL
        OR name !~ '^[a-z][a-z0-9_]{0,29}$'
        OR name ~ '__'
        OR name IN ('register', 'unregister')
        OR protocol IS DISTINCT FROM 1
        OR NOT backends.valid_capabilities(capabilities)
        OR jsonb_typeof(options) IS DISTINCT FROM 'object'
        -- The handler: a stable function of the extension owner in the schema backends,
        -- with one jsonb argument and a set of records.
        OR implementation.oid IS NULL
        OR implementation.pronamespace <> 'backends'::regnamespace
        OR implementation.proowner <> extension_owner
        OR implementation.prokind <> 'f'
        OR implementation.provolatile <> 's'
        OR implementation.pronargs <> 1
        OR implementation.proargtypes[0] <> 'jsonb'::regtype
        OR NOT implementation.proretset
        OR implementation.prorettype <> 'record'::regtype
    THEN
        RAISE EXCEPTION 'Invalid backend registration'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;

    INSERT INTO data_proxy.backends AS registered (name, handler, protocol, capabilities, options)
    VALUES (register.name, register.handler, register.protocol, register.capabilities, register.options)
    ON CONFLICT ON CONSTRAINT backends_pkey
    DO UPDATE SET
        handler = excluded.handler,
        protocol = excluded.protocol,
        capabilities = excluded.capabilities,
        options = excluded.options;
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION config.current(query jsonb DEFAULT '{}'::jsonb)
    RETURNS jsonb
    LANGUAGE plpgsql
    STABLE
    SET search_path = pg_catalog, pg_temp
    AS $function$
DECLARE
    document jsonb;
    view_name text := coalesce(query ->> 'view', 'full');
BEGIN
    IF query IS NULL OR jsonb_typeof(query) <> 'object' THEN
        RAISE EXCEPTION 'The configuration query must be an object'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;

    IF view_name NOT IN ('full', 'proxy') OR EXISTS (
        SELECT
        FROM jsonb_each(query) AS q
        WHERE q.key NOT IN ('view', 'project', 'schema')
            OR jsonb_typeof(q.value) <> 'string'
    ) THEN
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

    IF CURRENT_USER <> (
        SELECT pg_get_userbyid(relowner)
        FROM pg_class
        WHERE oid = 'config.projects'::regclass
    ) AND NOT rbac.can('read_config') THEN
        RAISE EXCEPTION 'The token lacks the read_config permission'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    document := schemas.export();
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
$function$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION schemas.export()
    RETURNS jsonb
    LANGUAGE sql
    STABLE
    AS $function$
    WITH grouped AS (
        SELECT w.*
        FROM rls.groups() AS w
        WHERE EXISTS (
            SELECT
            FROM config.tables AS t
            WHERE t.name = w.table_name
        )
    ),

    rules AS (
        SELECT table_name, jsonb_agg(grp ORDER BY sort_order) AS rls
        FROM grouped
        GROUP BY table_name
    ),

    table_list AS (
        SELECT
            t.schema,
            jsonb_agg(
                jsonb_build_object(
                    'name', t.name,
                    'strategy', t.strategy,
                    'n', t.n,
                    'backends', nullif(
                        t.backends,
                        '[{"backend":"duckdb","source":"ducklake","coverage":"synced"}]'::jsonb
                    ),
                    'cache_ttl', t.cache_ttl,
                    'unique_key', t.unique_key,
                    'rls', r.rls,
                    'ducklake', nullif(
                        jsonb_strip_nulls(
                            jsonb_build_object('partitioning', t.partitioning, 'sort', to_jsonb(t.sort))
                        ),
                        '{}'
                    )
                )
                ORDER BY t.name
            ) AS tables
        FROM config.tables AS t
        LEFT JOIN rules AS r ON t.name = r.table_name
        GROUP BY t.schema
    ),

    flat AS (
        SELECT
            s.name,
            jsonb_strip_nulls(
                jsonb_build_object(
                    'connection', s.connection,
                    'claim', s.claim,
                    'ducklake', nullif(
                        jsonb_strip_nulls(jsonb_build_object('encrypted', nullif(s.encrypted, FALSE))),
                        '{}'
                    ),
                    'tables', coalesce(l.tables, '[]'::jsonb)
                )
            ) AS body
        FROM config.schemas AS s
        LEFT JOIN table_list AS l ON s.name = l.schema
    ),

    members AS (
        SELECT s.project, jsonb_object_agg(s.short_name, f.body) AS schemas
        FROM config.schemas AS s
        INNER JOIN flat AS f ON s.name = f.name
        GROUP BY s.project
    )

    SELECT jsonb_build_object(
        'projects',
        coalesce(
            jsonb_object_agg(
                p.name, jsonb_build_object('schemas', coalesce(m.schemas, '{}'::jsonb))
            ),
            '{}'::jsonb
        )
    )
    FROM config.projects AS p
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

    IF EXISTS (
        SELECT
        FROM jsonb_object_keys(document) AS k
        WHERE k <> 'projects'
    ) THEN
        RAISE EXCEPTION 'The configuration document has an unknown field'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;

    IF NOT rbac.can('import_config') THEN
        RAISE EXCEPTION 'The token lacks the import_config permission'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    IF EXISTS (
        SELECT
        FROM schemas.parse(document) AS s
        CROSS JOIN LATERAL jsonb_array_elements(s.body -> 'tables') AS t
        WHERE t ? 'fallback'
    ) THEN
        RAISE EXCEPTION 'fallback is not supported. Use backends'
            USING ERRCODE = 'invalid_parameter_value';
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

INSERT INTO config.projects (name)
    SELECT p.key
    FROM jsonb_each(coalesce(document -> 'projects', '{}'::jsonb)) AS p
    WHERE p.key <> 'default'
        AND NOT EXISTS (
            SELECT
            FROM config.projects AS c
            WHERE c.name = p.key
        );

    INSERT INTO config.schemas (project, short_name, connection, claim, encrypted)
    SELECT
        s.project,
        s.short_name,
        s.body ->> 'connection',
        s.body ->> 'claim',
        coalesce((s.body #>> '{ducklake,encrypted}')::boolean, FALSE)
    FROM schemas.parse(document) AS s
    ON CONFLICT (name) DO UPDATE
    SET
        connection = excluded.connection,
        claim = excluded.claim,
        encrypted = excluded.encrypted;

    INSERT INTO config.tables (name, schema, strategy, n, backends, cache_ttl, unique_key, partitioning, sort)
    SELECT
        t.name,
        s.name,
        coalesce(t.strategy, 'full'),
        t.n,
        coalesce(t.backends, '[{"backend":"duckdb","source":"ducklake","coverage":"synced"}]'::jsonb),
        t.cache_ttl,
        t.unique_key,
        t.ducklake -> 'partitioning',
        nullif(ARRAY(SELECT jsonb_array_elements_text(t.ducklake -> 'sort')), '{}')
    FROM schemas.parse(document) AS s
    CROSS JOIN LATERAL jsonb_to_recordset(s.body -> 'tables') AS t (
        name text,
        strategy text,
        n integer,
        backends jsonb,
        cache_ttl integer,
        unique_key text,
        ducklake jsonb
    )
    ON CONFLICT (name) DO UPDATE
    SET
        strategy = excluded.strategy,
        n = excluded.n,
        backends = excluded.backends,
        cache_ttl = excluded.cache_ttl,
        unique_key = excluded.unique_key,
        partitioning = excluded.partitioning,
        sort = excluded.sort;

    PERFORM rls.write(t.name, coalesce(t.rls, '[]'::jsonb))
    FROM schemas.parse(document) AS s
    CROSS JOIN LATERAL jsonb_to_recordset(s.body -> 'tables') AS t (name text, rls jsonb);
END
$function$;
-- +goose StatementEnd

-- +goose Down
-- A rollback keeps these functions while their configuration columns remain available.
SELECT 1;
