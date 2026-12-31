-- +goose Up
-- Install the DuckDB backend after its core and engine dependencies exist.
-- +goose StatementBegin
DO $$
BEGIN
    IF NOT EXISTS(
        SELECT
        FROM
            pg_available_extensions
        WHERE
            name = 'pg_data_proxy_duckdb') THEN
    RAISE EXCEPTION 'The image lacks pg_data_proxy_duckdb'
        USING ERRCODE = 'feature_not_supported';
END IF;
END
$$;

-- +goose StatementEnd
-- Shared backend RPCs replace the per-schema listing functions.
-- squawk-ignore ban-drop-function
DROP FUNCTION api.files(text, text);
-- squawk-ignore ban-drop-function
DROP FUNCTION data_proxy.table_files(text, text);
-- +goose StatementBegin
DO $$
DECLARE item record;
BEGIN
 FOR item IN SELECT n.nspname,p.proname FROM pg_proc p
   JOIN pg_namespace n ON n.oid=p.pronamespace
   JOIN config.schemas s ON s.name=n.nspname
   WHERE p.proname='files' AND p.pronargs=1 AND p.proargtypes[0]='text'::regtype
     AND p.prosecdef AND p.prosrc LIKE '%ducklake_list_files%'
 LOOP
   EXECUTE format('DROP FUNCTION %I.%I(text)',item.nspname,item.proname);
 END LOOP;
END $$;
-- +goose StatementEnd

CREATE EXTENSION pg_data_proxy_duckdb VERSION '1.0.0';

-- +goose Down
-- squawk-ignore ban-drop-extension
-- Down removes the backend that this migration installs. PostgreSQL preserves dependent objects through RESTRICT.
DROP EXTENSION pg_data_proxy_duckdb;
