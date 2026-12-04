-- +goose Up
-- Install ltree and expose a scoped catalog of projects, schemas and tables. Native
-- parsing returns NULL for unsupported paths, and row policies control visibility.

CREATE EXTENSION IF NOT EXISTS ltree;

-- +goose StatementBegin
CREATE FUNCTION data_proxy.catalog_path(path text) RETURNS ltree
LANGUAGE plpgsql IMMUTABLE STRICT
SET search_path = pg_catalog, public, pg_temp AS $$
BEGIN
    RETURN path::ltree;
EXCEPTION
    WHEN syntax_error OR invalid_text_representation OR name_too_long OR program_limit_exceeded THEN
        RETURN NULL;
END
$$;
-- +goose StatementEnd
CREATE OR REPLACE VIEW config.catalog WITH (security_invoker = TRUE) AS
WITH entries AS (
    SELECT
        s.project,
        s.short_name AS schema_name,
        NULL::text AS table_name,
        s.name AS physical_schema
    FROM config.schemas AS s
    UNION ALL
    SELECT
        s.project,
        s.short_name,
        split_part(t.name, '.', -1) AS table_name,
        s.name AS physical_schema
    FROM config.tables AS t
    INNER JOIN config.schemas AS s ON t.schema = s.name
)

SELECT
    project,
    schema_name,
    table_name,
    physical_schema,
    data_proxy.catalog_path(concat_ws('.', project, schema_name, table_name)) AS path
FROM entries;

-- noqa: disable=RF05
-- +goose ENVSUB ON
GRANT SELECT ON config.catalog TO "${AUTH_USER_ROLE}";
REVOKE ALL ON FUNCTION data_proxy.catalog_path(text) FROM PUBLIC; -- noqa: CP02
GRANT EXECUTE ON FUNCTION data_proxy.catalog_path(text) TO "${AUTH_USER_ROLE}";
-- +goose ENVSUB OFF
-- noqa: enable=RF05

-- +goose Down
DROP VIEW config.catalog;
DROP FUNCTION data_proxy.catalog_path(text);

DROP EXTENSION ltree;
