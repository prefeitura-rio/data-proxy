-- +goose Up
-- Create serving metadata and remove obsolete generated function signatures. Update
-- stale-object cleanup and schema health reporting.

-- noqa: disable=CP02,LT05

CREATE TABLE data_proxy.meta (
    schema_name text NOT NULL,
    table_name text NOT NULL,
    source_table text NOT NULL,
    scope_path text NOT NULL,
    claim_setting text NOT NULL,
    data_path text NOT NULL,
    view text NOT NULL,
    max_rows bigint NOT NULL,
    columns jsonb NOT NULL,
    rls_mappings jsonb NOT NULL,
    fallbacks jsonb NOT NULL,
    PRIMARY KEY (schema_name, table_name)
);

REVOKE ALL ON data_proxy.meta FROM PUBLIC;

-- +goose StatementBegin
DO $$
DECLARE
    item record;
BEGIN
    FOR item IN
        SELECT p.oid::regprocedure AS signature
        FROM pg_proc AS p
        JOIN pg_namespace AS n ON n.oid = p.pronamespace
        JOIN config.schemas AS s ON s.name = n.nspname
        WHERE (p.proname LIKE 'dl\_changes\_%' AND p.pronargs = 2)
            OR (p.proname LIKE '%\_aggregate' AND p.pronargs = 0)
            OR (p.proname LIKE '%\_agg' AND p.pronargs = 0)
            OR (p.proname LIKE '%\_dl\_chg' AND p.pronargs = 2)
            OR (p.proname = 'dl_latest_snapshot' AND p.pronargs = 0)
            OR (p.proname = 'dl_table_files' AND p.pronargs = 1)
            OR (p.proname = 'dl_chg' AND p.pronargs = 3)
    LOOP
        EXECUTE format('DROP FUNCTION %s', item.signature);
    END LOOP;
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE PROCEDURE data_proxy.cleanup_stale_objects(
    IN p_config jsonb,
    IN p_schema_name text DEFAULT NULL::text
)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = pg_catalog, data_proxy, pg_temp
AS $$
DECLARE
    item record;
BEGIN
    FOR item IN
        WITH selected AS (
            SELECT name, value
            FROM jsonb_each(p_config -> 'schemas') AS schema_config(name, value)
            WHERE p_schema_name IS NULL OR name = p_schema_name
        ), wanted AS (
            SELECT s.name AS schema_name, split_part(t.value ->> 'name', '.', 3) AS table_name
            FROM selected AS s
            CROSS JOIN LATERAL jsonb_array_elements(s.value -> 'tables') AS t(value)
        )
        SELECT v.schemaname AS schema_name, v.viewname AS table_name
        FROM selected AS s
        INNER JOIN pg_views AS v ON v.schemaname = s.name
        WHERE v.viewname NOT IN ('access_policy', 'access_log')
            AND NOT EXISTS (
                SELECT FROM wanted AS w
                WHERE w.schema_name = v.schemaname AND w.table_name = v.viewname
            )
    LOOP
        EXECUTE format('DROP VIEW IF EXISTS %I.%I CASCADE', item.schema_name, item.table_name);
        EXECUTE format('DROP FUNCTION IF EXISTS %I.%I()', item.schema_name, item.table_name || '_fn');
        IF octet_length(item.table_name || '_dl_fn') <= 63 THEN
            EXECUTE format('DROP FUNCTION IF EXISTS %I.%I()', item.schema_name, item.table_name || '_dl_fn');
        END IF;
        DELETE FROM data_proxy.meta
        WHERE schema_name = item.schema_name AND table_name = item.table_name;
    END LOOP;
END
$$;
-- +goose StatementEnd

DROP VIEW console.health;
CREATE OR REPLACE VIEW console.health AS
WITH objects AS (
    SELECT
        n.nspname AS name,
        count(c.oid) FILTER (WHERE c.relkind = 'v')::int AS view_count
    FROM pg_catalog.pg_namespace AS n
    LEFT JOIN pg_catalog.pg_class AS c ON n.oid = c.relnamespace
    GROUP BY n.nspname
)

SELECT
    s.name,
    o.name IS NOT NULL AS schema_exists,
    coalesce(o.view_count, 0) AS view_count
FROM config.schemas AS s
LEFT JOIN objects AS o ON s.name = o.name
WHERE rbac.can('read_sync') AND rbac.mine(s.name);

-- +goose Down
DROP VIEW console.health;
CREATE OR REPLACE VIEW console.health AS
WITH objects AS (
    SELECT
        n.nspname AS name,
        bool_or(c.relname = 'access_policy') AS access_policy,
        count(c.oid) FILTER (WHERE c.relkind = 'v')::int AS view_count
    FROM pg_catalog.pg_namespace AS n
    LEFT JOIN pg_catalog.pg_class AS c ON n.oid = c.relnamespace
    GROUP BY n.nspname
)

SELECT
    s.name,
    o.name IS NOT NULL AS schema_exists,
    coalesce(o.access_policy, FALSE) AS access_policy,
    coalesce(o.view_count, 0) AS view_count
FROM config.schemas AS s
LEFT JOIN objects AS o ON s.name = o.name
WHERE rbac.can('read_sync') AND rbac.mine(s.name);

DROP TABLE data_proxy.meta;

-- +goose StatementBegin
CREATE OR REPLACE PROCEDURE data_proxy.cleanup_stale_objects(IN p_config jsonb, IN p_schema_name text DEFAULT NULL::text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'data_proxy', 'pg_temp'
AS $$
DECLARE
    target_schema text;
    target_table text;
BEGIN
    FOR target_schema IN
        SELECT name
        FROM jsonb_each(p_config -> 'schemas') AS config_schema(name, value)
        WHERE p_schema_name IS NULL OR config_schema.name = p_schema_name
    LOOP
        FOR target_table IN
            SELECT views.viewname
            FROM pg_views AS views
            WHERE views.schemaname = target_schema
              AND views.viewname NOT IN ('access_policy', 'access_log')
              AND NOT EXISTS (
                  SELECT 1
                  FROM jsonb_array_elements(
                      p_config -> 'schemas' -> target_schema -> 'tables'
                  ) AS config_table(value)
                  WHERE split_part(config_table.value ->> 'name', '.', 3) = views.viewname
              )
        LOOP
            EXECUTE format('DROP VIEW IF EXISTS %I.%I CASCADE', target_schema, target_table);
            EXECUTE format('DROP FUNCTION IF EXISTS %I.%I()', target_schema, target_table || '_fn');
            IF octet_length(target_table || '_aggregate') <= 63 THEN
                EXECUTE format('DROP FUNCTION IF EXISTS %I.%I()', target_schema, target_table || '_aggregate');
            END IF;
        END LOOP;
    END LOOP;
END;
$$;
-- +goose StatementEnd
