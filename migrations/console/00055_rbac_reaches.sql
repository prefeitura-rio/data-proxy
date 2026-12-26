-- +goose Up
-- Name token scope checks reaches.

-- The same release updates callers while PostgreSQL preserves object identity.
-- squawk-ignore renaming-object
ALTER FUNCTION rbac.mine(text, text) RENAME TO reaches;

-- The same release updates callers while PostgreSQL preserves object identity.
-- squawk-ignore renaming-object
ALTER FUNCTION rbac.mine(text) RENAME TO reaches;

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION rbac.reaches(schema_name text)
    RETURNS boolean
    LANGUAGE sql
    STABLE PARALLEL SAFE
    AS $function$
    SELECT
        rbac.reaches(schema_name, NULL)
$function$;

-- +goose StatementEnd
COMMENT ON FUNCTION rbac.reaches(text) IS
'Tell whether the token reaches a schema';

COMMENT ON FUNCTION rbac.reaches(text, text) IS
'Tell whether the token reaches a schema or project';

-- +goose Down

-- The same release updates callers while PostgreSQL preserves object identity.
-- squawk-ignore renaming-object
ALTER FUNCTION rbac.reaches(text, text) RENAME TO mine;

-- The same release updates callers while PostgreSQL preserves object identity.
-- squawk-ignore renaming-object
ALTER FUNCTION rbac.reaches(text) RENAME TO mine;

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION rbac.mine(schema_name text)
    RETURNS boolean
    LANGUAGE sql
    STABLE PARALLEL SAFE
    AS $function$
    SELECT
        rbac.mine(schema_name, NULL)
$function$;

-- +goose StatementEnd
