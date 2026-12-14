-- +goose Up
-- squawk-ignore-file renaming-object, ban-drop-function
-- Preserve the function identities and their grants. Stored policy dependencies follow the rename.
-- Legacy function bodies still call mine until the serving cleanup, so keep thin wrappers at both old signatures.
ALTER FUNCTION rbac.mine(text, text) RENAME TO reaches;
ALTER FUNCTION rbac.mine(text) RENAME TO reaches;

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION rbac.reaches(schema_name text)
 RETURNS boolean
 LANGUAGE sql
 STABLE PARALLEL SAFE
AS $function$
    SELECT rbac.reaches(schema_name, NULL)
$function$;
-- +goose StatementEnd
-- +goose StatementBegin
CREATE FUNCTION rbac.mine(schema_name text) RETURNS boolean
LANGUAGE sql STABLE PARALLEL SAFE AS $$ SELECT rbac.reaches(schema_name) $$;
-- +goose StatementEnd
-- +goose StatementBegin
CREATE FUNCTION rbac.mine(schema_name text, project_name text) RETURNS boolean
LANGUAGE sql STABLE PARALLEL SAFE AS $$
    SELECT rbac.reaches(schema_name, project_name)
$$;
-- +goose StatementEnd
REVOKE ALL ON FUNCTION rbac.mine(text), rbac.mine(text, text) FROM public;
-- +goose ENVSUB ON
GRANT EXECUTE ON FUNCTION rbac.mine(text),
rbac.mine(text, text) TO "${AUTH_USER_ROLE}",
"${AUTH_ANON_ROLE}";
-- +goose ENVSUB OFF
COMMENT ON FUNCTION rbac.reaches(text) IS 'Tell whether the token reaches a schema';
COMMENT ON FUNCTION rbac.reaches(text, text) IS 'Tell whether the token reaches a schema or project';
COMMENT ON FUNCTION rbac.mine(text) IS 'Legacy wrapper of rbac.reaches(text), until serving cleanup';
COMMENT ON FUNCTION rbac.mine(text, text) IS 'Legacy wrapper of rbac.reaches(text, text), until serving cleanup';

-- +goose Down
DROP FUNCTION rbac.mine(text);
DROP FUNCTION rbac.mine(text, text);
ALTER FUNCTION rbac.reaches(text, text) RENAME TO mine;
ALTER FUNCTION rbac.reaches(text) RENAME TO mine;
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION rbac.mine(schema_name text)
 RETURNS boolean
 LANGUAGE sql
 STABLE PARALLEL SAFE
AS $function$
    SELECT rbac.mine(schema_name, NULL)
$function$;
-- +goose StatementEnd
