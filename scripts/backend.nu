#!/usr/bin/env nu

# Initialize the backend databases, storage, roles and test fixtures of the devenv stack.

use lib.nu [
    checked
    dbos-migrate
    fail
    goose-up
    read-text
    run-sql
]

try {
    let roles = $env | select AUTH_ANON_ROLE AUTH_SERVING_ROLE AUTH_SIGNER_ROLE AUTH_USER_ROLE

    read-text $env.INIT_SQL | run-sql $env.ADMIN_URL
    checked 'Create the bucket' nu chart/files/scripts/create-s3-bucket.nu | ignore
    dbos-migrate $env.DBOS_SYSTEM_DATABASE_URL
    goose-up console $env.PG_DATABASE_URL --roles $roles
    goose-up ducklake $env.DUCKLAKE_ADMIN_URL --roles $roles
    checked 'Configure DuckLake' nu chart/files/scripts/configure-ducklake.nu | ignore
    checked 'Provision connections' nu chart/files/scripts/provision.nu | ignore
    let document = open $env.TEST_CONFIG_PATH | to json --raw
    "BEGIN; SELECT rbac.load(); SELECT config.current(document => :'document'::jsonb); COMMIT;"
    | checked 'Import test configuration' psql $env.PG_DATABASE_URL --no-psqlrc --quiet --set ON_ERROR_STOP=1 --set $'document=($document)'
    | ignore
    checked 'Provision the schemas' nu chart/files/scripts/provision.nu | ignore
    checked 'Seed the console' uv run --frozen --project sync python sync/tests/seeds/console.py | ignore
} catch {|err| fail $'Initialize the backend stack: ($err.msg)' }
