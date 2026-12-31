#!/usr/bin/env nu

# Prepare test databases with migrations, request roles, access rules and persistent DuckDB secrets.

use lib.nu [
    dbos-migrate
    fail
    goose-up
    render-template
    run-sql
    test-url
]

const DUCKDB_SETTINGS = [
    duckdb.unsafe_allow_execution_inside_functions
    duckdb.unsafe_allow_mixed_transactions
]

try {
    let port = $env.TEST_POSTGRES_PORT
    let templates = $env.DEVENV_ROOT | path join sync tests templates postgres

    let databases = [test_template test dbos_system]
    | each {|database|
        $DUCKDB_SETTINGS | each {|name| $"ALTER DATABASE ($database) SET ($name) = 'on';" }
    }
    | flatten
    | prepend [
        'CREATE DATABASE test_template;'
        'CREATE DATABASE dbos_system;'
        'CREATE DATABASE ducklake;'
        'CREATE DATABASE catalog_template;'
    ]
    | str join (char nl)
    $databases | run-sql (test-url postgres $port)

    render-template ($templates | path join fixture.sql) | run-sql (test-url test_template $port)

    for database in [test_template test dbos_system] {
        let url = test-url $database $port
        dbos-migrate $url
        goose-up console $url
        'DELETE FROM dbos.workflow_status;' | run-sql $url
    }

    for database in [ducklake catalog_template] {
        goose-up ducklake (test-url $database $port)
    }

    render-template ($templates | path join create_ducklake_catalog_secret.sql) {
        catalog_host: localhost
        catalog_port: $port
        catalog_database: ducklake
        catalog_user: test
        catalog_password: test
    } | run-sql (test-url test $port)
} catch {|err| fail $'Prepare the test databases: ($err.msg)' }
