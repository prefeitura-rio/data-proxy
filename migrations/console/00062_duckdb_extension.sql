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
CREATE EXTENSION pg_data_proxy_duckdb VERSION '1.0.0';

-- +goose Down
-- squawk-ignore ban-drop-extension
-- Down removes the backend that this migration installs. PostgreSQL preserves dependent objects through RESTRICT.
DROP EXTENSION pg_data_proxy_duckdb;
