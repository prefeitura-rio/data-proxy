-- +goose Up
-- Include foreign tables in serving cleanup and health counts.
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
-- Count foreign tables, which now serve the API.
CREATE OR REPLACE VIEW console.health AS
WITH objects AS (
    SELECT
        n.nspname AS name,
        count(c.oid) FILTER (WHERE c.relkind = 'f')::int AS view_count
    FROM
        pg_catalog.pg_namespace AS n
        LEFT JOIN pg_catalog.pg_class AS c ON n.oid = c.relnamespace
    GROUP BY
        n.nspname
)

SELECT
        s.name,
        o.name IS NOT NULL AS schema_exists,
        coalesce(o.view_count, 0) AS view_count
    FROM
        config.schemas AS s
    LEFT JOIN objects AS o ON s.name = o.name
WHERE
    rbac.can('read_sync')
    AND rbac.mine(s.name);

-- +goose Down
-- Restore the view-only cleanup.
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
    v.schemaname AS schema_name,
    v.viewname AS table_name
FROM
    selected AS s
    INNER JOIN pg_views AS v ON v.schemaname = s.name
WHERE
    v.viewname NOT IN ('access_policy', 'access_log')
    AND NOT EXISTS (
        SELECT
        FROM
            wanted AS w
        WHERE
            w.schema_name = v.schemaname
            AND w.table_name = v.viewname)
        LOOP
            EXECUTE format('DROP VIEW IF EXISTS %I.%I CASCADE', item.schema_name, item.table_name);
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
-- Restore the count of views.
CREATE OR REPLACE VIEW console.health AS
WITH objects AS (
    SELECT
        n.nspname AS name,
        count(c.oid) FILTER (WHERE c.relkind = 'v')::int AS view_count
    FROM
        pg_catalog.pg_namespace AS n
        LEFT JOIN pg_catalog.pg_class AS c ON n.oid = c.relnamespace
    GROUP BY
        n.nspname
)

SELECT
        s.name,
        o.name IS NOT NULL AS schema_exists,
        coalesce(o.view_count, 0) AS view_count
    FROM
        config.schemas AS s
    LEFT JOIN objects AS o ON s.name = o.name
WHERE
    rbac.can('read_sync')
    AND rbac.mine(s.name);
