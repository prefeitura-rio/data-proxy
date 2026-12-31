-- +goose Up
-- Name the configuration RPC current instead of repeating its schema name.

-- The same release updates callers while PostgreSQL preserves object identity.
-- squawk-ignore renaming-object
ALTER FUNCTION config.config(jsonb) RENAME TO CURRENT;

-- The same release updates callers while PostgreSQL preserves object identity.
-- squawk-ignore renaming-object
ALTER FUNCTION config.config(jsonb, boolean) RENAME TO CURRENT;

COMMENT ON FUNCTION config.current(jsonb) IS
'Export the configuration in the reach of the caller
The query document selects the scope. The anonymous proxy role receives a restricted projection.';

COMMENT ON FUNCTION config.current(jsonb, boolean) IS
'Import a configuration document, or preview the import
A preview leaves no persistent change.';

-- +goose Down

-- The same release updates callers while PostgreSQL preserves object identity.
-- squawk-ignore renaming-object
ALTER FUNCTION config.current(jsonb, boolean) RENAME TO CONFIG;

-- The same release updates callers while PostgreSQL preserves object identity.
-- squawk-ignore renaming-object
ALTER FUNCTION config.current(jsonb) RENAME TO CONFIG;

COMMENT ON FUNCTION config.config(jsonb) IS
'Export the configuration in the reach of the caller
The query document selects the scope. The anonymous proxy role receives a restricted projection.';

COMMENT ON FUNCTION config.config(jsonb, boolean) IS
'Import a configuration document, or preview the import
A preview leaves no persistent change.';
