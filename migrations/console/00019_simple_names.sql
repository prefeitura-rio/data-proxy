-- +goose Up
-- Refuses a claim of a schema and a unit type of a row rule that are not a plain word.
-- The sync writes both into the SQL of the functions of a table, so a quote in either
-- one ended the string. data_proxy.pre_request() keeps only a claim whose name matches
-- the same pattern, so a schema with another claim never read a row.
ALTER TABLE console.schemas
ADD CONSTRAINT schemas_claim_name CHECK (claim ~ '^[A-Za-z_][A-Za-z0-9_]*$');

ALTER TABLE console.rls
ADD CONSTRAINT rls_unit_type_name CHECK (unit_type ~ '^[A-Za-z_][A-Za-z0-9_]*$');

-- +goose Down
ALTER TABLE console.rls DROP CONSTRAINT rls_unit_type_name;

ALTER TABLE console.schemas DROP CONSTRAINT schemas_claim_name;
