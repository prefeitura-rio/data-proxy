-- +goose Up
-- Restrict stale serving cleanup to plugin-owned foreign tables and metadata.
-- +goose StatementBegin
CREATE OR REPLACE PROCEDURE data_proxy.cleanup_stale_objects(
    IN p_config jsonb, IN p_schema_name text DEFAULT NULL::text
)
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $$
DECLARE
    item record;
BEGIN
    FOR item IN WITH selected AS (
        SELECT
            s.name,
            s.body
        FROM
            schemas.parse(p_config) AS s
        WHERE
            p_schema_name IS NULL
            OR s.name = p_schema_name
),
wanted AS (
    SELECT
        s.name AS schema_name,
        split_part(t.value ->> 'name', '.', -1) AS table_name
    FROM
        selected AS s
        CROSS JOIN LATERAL jsonb_array_elements(s.body -> 'tables') AS t(value))
SELECT
    n.nspname AS schema_name,
    c.relname AS table_name
FROM
    selected AS s
    JOIN pg_namespace AS n ON n.nspname = s.name
    JOIN pg_class AS c ON c.relnamespace = n.oid
    JOIN pg_foreign_table AS t ON t.ftrelid = c.oid
    JOIN pg_foreign_server AS f ON f.oid = t.ftserver
    JOIN pg_foreign_data_wrapper AS w ON w.oid = f.srvfdw
WHERE
    w.fdwname = 'pg_data_proxy'
    AND NOT EXISTS (
        SELECT
        FROM
            wanted AS desired
        WHERE
            desired.schema_name = n.nspname
            AND desired.table_name = c.relname)
        LOOP
            EXECUTE format('DROP FOREIGN TABLE IF EXISTS %I.%I', item.schema_name, item.table_name);
        END LOOP;

        DELETE FROM data_proxy.meta AS m USING schemas.parse(p_config) AS s
    WHERE m.schema_name = s.name
        AND (p_schema_name IS NULL
            OR s.name = p_schema_name)
        AND NOT EXISTS (
            SELECT
            FROM
                jsonb_array_elements(s.body -> 'tables') AS t(value)
            WHERE
                split_part(t.value ->> 'name', '.', -1) = m.table_name);
END
$$;

-- +goose StatementEnd
-- +goose ENVSUB ON
REVOKE ALL ON PROCEDURE data_proxy.cleanup_stale_objects(jsonb, text) FROM public,
"${AUTH_USER_ROLE}";

-- +goose ENVSUB OFF
COMMENT ON PROCEDURE data_proxy.cleanup_stale_objects (jsonb, text) IS
'Remove stale plugin-owned foreign tables and metadata
Owner-only cleanup of plugin foreign tables and metadata outside the desired table list. Preserve unrelated views, functions and dependent objects.';

-- +goose Down
-- The previous implementation keeps the owner-only ACL during downgrade.
-- +goose StatementBegin
CREATE OR REPLACE PROCEDURE data_proxy.cleanup_stale_objects(
    IN p_config jsonb, IN p_schema_name text DEFAULT NULL::text
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, data_proxy, pg_temp
AS $$
DECLARE
    item record;
BEGIN
    FOR item IN WITH selected AS (
        SELECT
            name,
            value
        FROM
            jsonb_each(p_config -> 'schemas') AS schema_config(name,
                value)
        WHERE
            p_schema_name IS NULL
            OR name = p_schema_name
),
wanted AS (
    SELECT
        s.name AS schema_name,
        split_part(t.value ->> 'name', '.', 3) AS table_name
    FROM
        selected AS s
        CROSS JOIN LATERAL jsonb_array_elements(s.value -> 'tables') AS t(value))
SELECT
    n.nspname AS schema_name,
    v.relname AS table_name,
    v.relkind
FROM
    selected AS s
    INNER JOIN pg_namespace AS n ON n.nspname = s.name
    INNER JOIN pg_class AS v ON v.relnamespace = n.oid
        AND v.relkind IN ('v', 'f')
WHERE
    v.relname NOT IN ('access_policy', 'access_log')
    AND NOT EXISTS (
        SELECT
        FROM
            wanted AS w
        WHERE
            w.schema_name = n.nspname
            AND w.table_name = v.relname)
        LOOP
            EXECUTE format('DROP %s IF EXISTS %I.%I CASCADE', CASE WHEN item.relkind = 'f' THEN
                    'FOREIGN TABLE'
                ELSE
                    'VIEW'
                END, item.schema_name, item.table_name);
            EXECUTE format('DROP FUNCTION IF EXISTS %I.%I()', item.schema_name, item.table_name || '_fn');
            IF octet_length(item.table_name || '_dl_fn') <= 63 THEN
                EXECUTE format('DROP FUNCTION IF EXISTS %I.%I()', item.schema_name, item.table_name || '_dl_fn');
            END IF;
            DELETE FROM data_proxy.meta
            WHERE schema_name = item.schema_name
                AND table_name = item.table_name;
        END LOOP;
END
$$;

-- +goose StatementEnd
