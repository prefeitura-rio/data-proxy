-- +goose Up
-- Install pg_data_proxy after every PostgreSQL instance has the extension files.
-- Refuse when the image lacks it, or when another installation exists.
-- Down drops the extension and refuses while a server or foreign table depends on it.

-- Refuse when the image has no pg_data_proxy.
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

-- Load the library first, so that a missing or wrong library fails here.
LOAD '$libdir/pg_data_proxy';
CREATE EXTENSION IF NOT EXISTS pg_data_proxy VERSION '1.0.0';

-- Refuse an existing installation with another version, schema or owner.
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

-- Keep the wrapper and its functions private to the owner.
REVOKE ALL ON FOREIGN DATA WRAPPER pg_data_proxy FROM public;
REVOKE ALL ON FUNCTION data_proxy.pg_data_proxy_handler() FROM public;
REVOKE ALL ON FUNCTION data_proxy.pg_data_proxy_validator(text[], oid) FROM public;
REVOKE ALL ON FUNCTION data_proxy.pg_data_proxy_range_filter(
    jsonb, text, text
) FROM public;

-- +goose Down
-- No CASCADE: the drop fails while a server or foreign table still depends on it.
DROP EXTENSION IF EXISTS pg_data_proxy;
