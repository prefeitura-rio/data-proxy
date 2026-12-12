-- +goose Up
-- squawk-ignore-file prefer-robust-stmts, constraint-missing-not-valid, ban-drop-constraint, ban-drop-domain, ban-create-domain-with-constraint
-- The migration replaces text columns with domains in one release, and the tables hold configuration rows only.
-- noqa: disable=LT05,CP02
-- Give each name rule one definition. The CHECK constraints of the config tables test their column
-- with pg_input_is_valid() against a domain, so the regular expression exists once.
-- The columns keep the type text, because a column type change fails while a policy or a view uses the column.
-- The Go provider and the console keep their own copy of each rule, because they run outside the database.

CREATE DOMAIN config.project_name AS text CHECK (VALUE ~ '^[a-z][a-z0-9]{0,29}$');
CREATE DOMAIN config.schema_name AS text CHECK (VALUE ~ '^[a-z][a-z0-9_]{0,55}$');
CREATE DOMAIN config.claim_name AS text CHECK (VALUE ~ '^[A-Za-z_][A-Za-z0-9_]*$');

COMMENT ON DOMAIN config.project_name IS 'A project name: lower case letters and digits, at most 30 characters';
COMMENT ON DOMAIN config.schema_name IS 'The short name of a schema: lower case letters, digits and underscores, at most 56 characters';
COMMENT ON DOMAIN config.claim_name IS 'The name of a token claim: letters, digits and underscores, not starting with a digit';

ALTER TABLE config.projects
DROP CONSTRAINT projects_name_check,
ADD CONSTRAINT projects_name_check CHECK (pg_input_is_valid(name, 'config.project_name'));

ALTER TABLE config.schemas
DROP CONSTRAINT schemas_name_check,
DROP CONSTRAINT schemas_short_name_check,
DROP CONSTRAINT schemas_claim_name,
ADD CONSTRAINT schemas_name_check CHECK (pg_input_is_valid(name, 'config.schema_name')),
ADD CONSTRAINT schemas_short_name_check CHECK (pg_input_is_valid(short_name, 'config.schema_name')),
ADD CONSTRAINT schemas_claim_name CHECK (pg_input_is_valid(claim, 'config.claim_name'));

-- +goose Down
ALTER TABLE config.schemas
DROP CONSTRAINT schemas_name_check,
DROP CONSTRAINT schemas_short_name_check,
DROP CONSTRAINT schemas_claim_name,
ADD CONSTRAINT schemas_name_check CHECK (name ~ '^[a-z][a-z0-9_]{0,55}$'),
ADD CONSTRAINT schemas_short_name_check CHECK (short_name ~ '^[a-z][a-z0-9_]{0,55}$'),
ADD CONSTRAINT schemas_claim_name CHECK (claim ~ '^[A-Za-z_][A-Za-z0-9_]*$');

ALTER TABLE config.projects
DROP CONSTRAINT projects_name_check,
ADD CONSTRAINT projects_name_check CHECK (name ~ '^[a-z][a-z0-9]{0,29}$');

DROP DOMAIN config.claim_name;
DROP DOMAIN config.schema_name;
DROP DOMAIN config.project_name;
