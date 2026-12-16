-- +goose Up
-- Centralize configuration name validation without changing column types.

-- The new domain validates input without changing existing column types.
-- squawk-ignore ban-create-domain-with-constraint
CREATE DOMAIN config.project_name AS text CHECK (value ~ '^[a-z][a-z0-9]{0,29}$');

-- The new domain validates input without changing existing column types.
-- squawk-ignore ban-create-domain-with-constraint
CREATE DOMAIN config.schema_name AS text CHECK (value ~ '^[a-z][a-z0-9_]{0,55}$');

-- The new domain validates input without changing existing column types.
-- squawk-ignore ban-create-domain-with-constraint
CREATE DOMAIN config.claim_name AS text CHECK (value ~ '^[A-Za-z_][A-Za-z0-9_]*$');

COMMENT ON DOMAIN config.project_name IS
'Project name with lowercase letters and digits
A project name: lower case letters and digits, at most 30 characters';

COMMENT ON DOMAIN config.schema_name IS
'Schema name with lowercase letters, digits and underscores
The short name of a schema: lower case letters, digits and underscores, at most 56 characters';

COMMENT ON DOMAIN config.claim_name IS
'Token claim identifier without an initial digit
The name of a token claim: letters, digits and underscores, not starting with a digit';

ALTER TABLE config.projects
    -- The same transaction replaces the validation constraint.
    -- squawk-ignore ban-drop-constraint,prefer-robust-stmts
    DROP CONSTRAINT projects_name_check,
    -- Configuration tables are small and require immediate validation.
    -- squawk-ignore constraint-missing-not-valid
    ADD CONSTRAINT projects_name_check CHECK (
        pg_input_is_valid(name, 'config.project_name')
    );

ALTER TABLE config.schemas
    -- The same transaction replaces the validation constraint.
    -- squawk-ignore ban-drop-constraint,prefer-robust-stmts
    DROP CONSTRAINT schemas_name_check,
    -- The same transaction replaces the validation constraint.
    -- squawk-ignore ban-drop-constraint,prefer-robust-stmts
    DROP CONSTRAINT schemas_short_name_check,
    -- The same transaction replaces the validation constraint.
    -- squawk-ignore ban-drop-constraint,prefer-robust-stmts
    DROP CONSTRAINT schemas_claim_name,
    -- Configuration tables are small and require immediate validation.
    -- squawk-ignore constraint-missing-not-valid
    ADD CONSTRAINT schemas_name_check CHECK (
        pg_input_is_valid(name, 'config.schema_name')
    ),
    -- Configuration tables are small and require immediate validation.
    -- squawk-ignore constraint-missing-not-valid
    ADD CONSTRAINT schemas_short_name_check CHECK (
        pg_input_is_valid(short_name, 'config.schema_name')
    ),
    -- Configuration tables are small and require immediate validation.
    -- squawk-ignore constraint-missing-not-valid
    ADD CONSTRAINT schemas_claim_name CHECK (
        pg_input_is_valid(claim, 'config.claim_name')
    );

-- +goose Down
ALTER TABLE config.schemas
    -- The same transaction replaces the validation constraint.
    -- squawk-ignore ban-drop-constraint,prefer-robust-stmts
    DROP CONSTRAINT schemas_name_check,
    -- The same transaction replaces the validation constraint.
    -- squawk-ignore ban-drop-constraint,prefer-robust-stmts
    DROP CONSTRAINT schemas_short_name_check,
    -- The same transaction replaces the validation constraint.
    -- squawk-ignore ban-drop-constraint,prefer-robust-stmts
    DROP CONSTRAINT schemas_claim_name,
    -- Configuration tables are small and require immediate validation.
    -- squawk-ignore constraint-missing-not-valid
    ADD CONSTRAINT schemas_name_check CHECK (name ~ '^[a-z][a-z0-9_]{0,55}$'),
    -- Configuration tables are small and require immediate validation.
    -- squawk-ignore constraint-missing-not-valid
    ADD CONSTRAINT schemas_short_name_check CHECK (
        short_name ~ '^[a-z][a-z0-9_]{0,55}$'
    ),
    -- Configuration tables are small and require immediate validation.
    -- squawk-ignore constraint-missing-not-valid
    ADD CONSTRAINT schemas_claim_name CHECK (claim ~ '^[A-Za-z_][A-Za-z0-9_]*$');

ALTER TABLE config.projects
    -- The same transaction replaces the validation constraint.
    -- squawk-ignore ban-drop-constraint,prefer-robust-stmts
    DROP CONSTRAINT projects_name_check,
    -- Configuration tables are small and require immediate validation.
    -- squawk-ignore constraint-missing-not-valid
    ADD CONSTRAINT projects_name_check CHECK (name ~ '^[a-z][a-z0-9]{0,29}$');

-- Rollback removes only domains that this branch creates.
-- squawk-ignore ban-drop-domain
DROP DOMAIN config.claim_name;

-- Rollback removes only domains that this branch creates.
-- squawk-ignore ban-drop-domain
DROP DOMAIN config.schema_name;

-- Rollback removes only domains that this branch creates.
-- squawk-ignore ban-drop-domain
DROP DOMAIN config.project_name;
