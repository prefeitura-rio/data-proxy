-- +goose Up
-- Core integration tests need no engine extensions from platform migration 1.
-- Migrations 2 through 61 still run unchanged against native PostgreSQL.
SELECT 1;

-- +goose Down
SELECT 1;
