-- +goose Up
-- Creates the roles of migrations/rbac.json and loads its rules. The runner of goose sets
-- RBAC_RULES to the base64 of the file, so the text needs no quoting. A change of a role is
-- a new migration that calls rbac.install again, because goose runs each file once.

-- noqa: disable=RF05
-- +goose ENVSUB ON
SELECT rbac.install(
    convert_from(decode('${RBAC_RULES}', 'base64'), 'UTF8')::jsonb,
    encode(sha256(decode('${RBAC_RULES}', 'base64')), 'hex'),
    '${AUTH_ANON_ROLE}',
    '${AUTH_USER_ROLE}',
    '${AUTH_SERVING_ROLE}'
);
-- +goose ENVSUB OFF

-- +goose Down
DELETE FROM rbac.roles;

DELETE FROM rbac.known;

UPDATE rbac.revision SET value = value + 1;
