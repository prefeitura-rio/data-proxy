-- +goose Up
-- Add claim and unit-type validation to this branch's config schema.
-- Published main migration 19 has these checks in the console schema, but this
-- branch reserves version 19 for ltree. Keep versions 1 through 31 unchanged.
ALTER TABLE config.schemas
ADD CONSTRAINT schemas_claim_name CHECK (claim ~ '^[A-Za-z_][A-Za-z0-9_]*$');

ALTER TABLE config.rls
ADD CONSTRAINT rls_unit_type_name CHECK (unit_type ~ '^[A-Za-z_][A-Za-z0-9_]*$');

-- +goose Down
ALTER TABLE config.rls DROP CONSTRAINT rls_unit_type_name;

ALTER TABLE config.schemas DROP CONSTRAINT schemas_claim_name;
