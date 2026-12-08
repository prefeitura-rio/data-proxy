-- +goose Up
-- Install only after every PostgreSQL instance has the matching extension files.

-- +goose StatementBegin
DO $$
BEGIN
    IF NOT EXISTS (SELECT FROM pg_catalog.pg_available_extensions WHERE name = 'pg_data_proxy') THEN
        RAISE EXCEPTION 'The PostgreSQL image lacks pg_data_proxy. Install the image on every instance before this migration.'
            USING ERRCODE = 'undefined_file';
    END IF;
END
$$;
-- +goose StatementEnd

LOAD '$libdir/pg_data_proxy';
CREATE EXTENSION IF NOT EXISTS pg_data_proxy VERSION '1.0.0';

-- +goose StatementBegin
DO $$
BEGIN
    IF NOT EXISTS (
        SELECT FROM pg_catalog.pg_extension AS e
        WHERE e.extname = 'pg_data_proxy' AND e.extversion = '1.0.0'
            AND e.extnamespace = 'data_proxy'::regnamespace
            AND e.extowner = (SELECT oid FROM pg_catalog.pg_roles WHERE rolname = current_user)
    ) THEN
        RAISE EXCEPTION 'pg_data_proxy must use version 1.0.0, schema data_proxy and the migration owner. Resolve the existing installation before retrying.'
            USING ERRCODE = 'object_not_in_prerequisite_state';
    END IF;
END
$$;
-- +goose StatementEnd

REVOKE ALL ON FOREIGN DATA WRAPPER pg_data_proxy FROM public;
REVOKE ALL ON FUNCTION data_proxy.pg_data_proxy_handler() FROM public;
REVOKE ALL ON FUNCTION data_proxy.pg_data_proxy_validator(text[], oid) FROM public;

-- +goose Down
-- Refuse rollback when a server or foreign table still depends on the extension.
DROP EXTENSION IF EXISTS pg_data_proxy;
