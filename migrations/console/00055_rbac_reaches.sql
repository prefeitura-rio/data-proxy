-- +goose Up
-- Rename token scope checks to reaches while preserving existing callers.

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
-- +goose StatementBegin
CREATE FUNCTION rbac.mine(schema_name text)
    RETURNS boolean
    LANGUAGE sql
    STABLE PARALLEL SAFE
    AS $$
    SELECT
        rbac.reaches(schema_name)
$$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE FUNCTION rbac.mine(schema_name text, project_name text)
    RETURNS boolean
    LANGUAGE sql
    STABLE PARALLEL SAFE
    AS $$
    SELECT
        rbac.reaches(schema_name, project_name)
$$;

-- +goose StatementEnd
REVOKE ALL ON FUNCTION rbac.mine(text), rbac.mine(text, text) FROM public;

-- +goose ENVSUB ON
GRANT EXECUTE ON FUNCTION rbac.mine(text),
rbac.mine(text, text) TO "${AUTH_USER_ROLE}",
"${AUTH_ANON_ROLE}";

-- +goose ENVSUB OFF
COMMENT ON FUNCTION rbac.reaches(text) IS
'Tell whether the token reaches a schema';

COMMENT ON FUNCTION rbac.reaches(text, text) IS
'Tell whether the token reaches a schema or project';

COMMENT ON FUNCTION rbac.mine(text) IS
'Legacy wrapper of rbac.reaches(text), until serving cleanup';

COMMENT ON FUNCTION rbac.mine(text, text) IS
'Legacy wrapper of rbac.reaches(text, text), until serving cleanup';

-- +goose Down

-- Rollback removes a branch-owned function or restores its previous name.
-- squawk-ignore ban-drop-function
DROP FUNCTION rbac.mine(text);

-- Rollback removes a branch-owned function or restores its previous name.
-- squawk-ignore ban-drop-function
DROP FUNCTION rbac.mine(text, text);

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
