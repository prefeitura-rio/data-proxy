-- +goose Up
-- Replace fallback flags with ordered read backend definitions.
-- Convert stored routing intent before removing the old configuration field.
ALTER TABLE config.tables
    -- Goose rolls back the entire migration if this statement fails.
    -- squawk-ignore prefer-robust-stmts
    ADD COLUMN backends jsonb NOT NULL
    DEFAULT '[{"backend":"duckdb","source":"ducklake","coverage":"synced"}]' CHECK (
        data_proxy.valid_backends(backends)
    ),
    -- squawk-ignore prefer-robust-stmts
    ADD COLUMN unique_key text CHECK (unique_key <> '');

COMMENT ON COLUMN config.tables.unique_key IS
'Owner-declared column that is unique and never NULL
Allows an exact total order for backend top-N limits.';

COMMENT ON COLUMN config.tables.backends IS
'Ordered read backends
Source selection on config.schemas controls ingestion only.';

-- +goose ENVSUB ON
GRANT INSERT (backends, unique_key),
UPDATE (backends, unique_key) ON config.tables TO "${AUTH_USER_ROLE}";

-- +goose ENVSUB OFF
-- Preserve the routing intent of stored rows once, rather than accept the old input shape at runtime.
UPDATE
    config.tables AS t
SET
    backends
    = jsonb_build_array(
        jsonb_build_object(
            'backend', 'duckdb', 'source', 'ducklake', 'coverage', 'synced'
        ),
        jsonb_build_object('backend', 'duckdb', 'source', s.connection)
    )
FROM
    config.schemas AS s
WHERE
    s.name = t.schema
    AND t.fallback;

ALTER TABLE config.tables
    -- The hard cut converts this metadata before removing its old representation.
    -- squawk-ignore ban-drop-column,prefer-robust-stmts
    DROP COLUMN fallback;

ALTER TABLE config.tables
    -- Goose rolls back the entire migration if this statement fails.
    -- squawk-ignore prefer-robust-stmts
    ADD CONSTRAINT tables_partition_window CHECK (
        strategy = 'partitioned' OR n IS NULL
    ) NOT VALID;

-- Goose rolls back the entire migration if this statement fails.
-- squawk-ignore prefer-robust-stmts
ALTER TABLE config.tables VALIDATE CONSTRAINT tables_partition_window;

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
        jsonb_agg(jsonb_build_object('name', t.name, 'strategy', t.strategy, 'n', t.n, 'backends', nullif(t.backends, '[{"backend":"duckdb","source":"ducklake","coverage":"synced"}]'::jsonb), 'cache_ttl', t.cache_ttl, 'rls', r.rls, 'ducklake', nullif(jsonb_strip_nulls(jsonb_build_object('partitioning', t.partitioning, 'sort', to_jsonb(t.sort))), '{}'))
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

    IF EXISTS(
        SELECT
        FROM
            schemas.parse(document) AS s
        CROSS JOIN LATERAL jsonb_array_elements(s.body -> 'tables') AS t
    WHERE
        t ? 'fallback') THEN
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

INSERT INTO config.tables(name, schema, strategy, n, backends, cache_ttl, partitioning, sort)
SELECT
    t.name,
    s.name,
    coalesce(t.strategy, 'full'),
    t.n,
    coalesce(t.backends, '[{"backend":"duckdb","source":"ducklake","coverage":"synced"}]'::jsonb),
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
        backends jsonb,
        cache_ttl integer,
        ducklake jsonb)
ON CONFLICT(name)
    DO UPDATE SET
        strategy = excluded.strategy,
        n = excluded.n,
        backends = excluded.backends,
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
-- +goose Down
-- Reject a downgrade that cannot represent the configured backends.
-- +goose StatementBegin
DO $$
BEGIN
    IF EXISTS(
        SELECT
        FROM
            config.tables t
            JOIN config.schemas s ON s.name = t.schema
        WHERE
            t.backends <> '[{"backend":"duckdb","source":"ducklake","coverage":"synced"}]'::jsonb
            AND(t.strategy <> 'partitioned'
                OR t.backends <> jsonb_build_array(jsonb_build_object('backend', 'duckdb', 'source', 'ducklake', 'coverage', 'synced'), jsonb_build_object('backend', 'duckdb', 'source', s.connection)))) THEN
    RAISE EXCEPTION 'Cannot downgrade custom read backend configurations'
        USING ERRCODE = 'feature_not_supported';
END IF;
END
$$;

-- +goose StatementEnd
-- Down replaces this guard with the original combined constraint in the same transaction.
-- squawk-ignore ban-drop-constraint
ALTER TABLE config.tables
    -- The same transaction replaces the validation constraint.
    -- squawk-ignore ban-drop-constraint,prefer-robust-stmts
    DROP CONSTRAINT tables_partition_window;

ALTER TABLE config.tables
    -- Goose rolls back the entire migration if this statement fails.
    -- squawk-ignore prefer-robust-stmts
    ADD COLUMN fallback boolean NOT NULL DEFAULT FALSE;

COMMENT ON COLUMN config.tables.fallback IS
'Allow the legacy source fallback';

-- +goose ENVSUB ON
GRANT INSERT (fallback), UPDATE (fallback) ON config.tables TO "${AUTH_USER_ROLE}";

-- +goose ENVSUB OFF
UPDATE
    config.tables
SET
    fallback = jsonb_array_length(backends) > 1;

ALTER TABLE config.tables
    -- Goose rolls back the entire migration if this statement fails.
    -- squawk-ignore prefer-robust-stmts
    ADD CONSTRAINT tables_check CHECK (
        strategy = 'partitioned' OR (n IS NULL AND NOT fallback)
    ) NOT VALID;

-- Goose rolls back the entire migration if this statement fails.
-- squawk-ignore prefer-robust-stmts
ALTER TABLE config.tables VALIDATE CONSTRAINT tables_check;

ALTER TABLE config.tables
    -- The hard cut converts this metadata before removing its old representation.
    -- squawk-ignore ban-drop-column,prefer-robust-stmts
    DROP COLUMN backends,
    -- squawk-ignore ban-drop-column,prefer-robust-stmts
    DROP COLUMN unique_key;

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
            k NOT IN('projects', 'schemas')) THEN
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
