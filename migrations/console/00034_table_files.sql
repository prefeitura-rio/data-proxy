-- +goose Up
-- Expose table files through console.files after permission, schema and encryption
-- checks. Keep the underlying helper private.

-- noqa: disable=CP02,LT05

ALTER FUNCTION console.table_files(schema_name text, table_name text) SET SCHEMA data_proxy;
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.table_files(schema_name text, table_name text)
RETURNS TABLE (path text, size_bytes bigint, delete_file text)
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
BEGIN
    IF NOT rbac.can('read_files') OR NOT rbac.mine(schema_name) OR NOT EXISTS (
        SELECT FROM config.tables AS t
        WHERE t.schema = schema_name AND t.name = table_name
    ) THEN
        RAISE EXCEPTION 'The token has no access to this table'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    IF EXISTS (SELECT FROM config.schemas AS s WHERE s.name = schema_name AND s.encrypted) THEN
        RAISE EXCEPTION 'The files of schema % are encrypted', schema_name
            USING ERRCODE = 'PT409';
    END IF;

    RETURN QUERY EXECUTE format(
        'SELECT f.path, f.size_bytes, f.delete_file FROM %I.files($1) AS f',
        schema_name
    ) USING split_part(table_name, '.', -1);
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION console.files(schema text, "table" text)
RETURNS TABLE (path text, size_bytes bigint, delete_file text)
LANGUAGE sql
STABLE
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
    SELECT * FROM data_proxy.table_files($1, $2)
$$;
-- +goose StatementEnd

-- noqa: disable=RF05
-- +goose ENVSUB ON
REVOKE ALL ON FUNCTION console.files(schema text, "table" text) FROM PUBLIC, "${AUTH_USER_ROLE}", "${AUTH_ANON_ROLE}";
GRANT EXECUTE ON FUNCTION console.files(schema text, "table" text) TO "${AUTH_USER_ROLE}";

-- +goose ENVSUB OFF
-- noqa: enable=RF05

-- +goose Down
DROP FUNCTION console.files(schema text, "table" text);
ALTER FUNCTION data_proxy.table_files(schema_name text, table_name text) SET SCHEMA console;

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION console.table_files(schema_name text, table_name text)
RETURNS TABLE (path text, size_bytes bigint, delete_file text)
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
BEGIN
    IF NOT rbac.can('read_files') OR NOT rbac.mine(schema_name) OR NOT EXISTS (
        SELECT FROM console.tables AS t
        WHERE t.schema = schema_name AND t.name = table_name
    ) THEN
        RAISE EXCEPTION 'The token has no access to this table'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    IF EXISTS (SELECT FROM console.schemas AS s WHERE s.name = schema_name AND s.encrypted) THEN
        RAISE EXCEPTION 'The files of schema % are encrypted', schema_name
            USING ERRCODE = 'PT409';
    END IF;

    RETURN QUERY EXECUTE format(
        'SELECT f.path, f.size_bytes, f.delete_file FROM %I.dl_table_files($1) AS f',
        schema_name
    ) USING regexp_replace(table_name, '^.*\.', '');
END
$$;
-- +goose StatementEnd
