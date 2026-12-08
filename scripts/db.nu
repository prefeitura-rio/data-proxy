use lib.nu [
    read-text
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

# Prepare test databases with migrations, request roles, access rules and persistent DuckDB secrets.
def main []: nothing -> nothing {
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

    let rules_text = read-text ($env.DEVENV_ROOT | path join chart files config rbac.toml)
    let rules = try {
        $rules_text | from toml
    } catch {|err|
        fail $'Cannot parse rbac.toml: ($err.msg)'
    }

    let rbac_sql = render-template ($env.DEVENV_ROOT | path join chart files templates postgres load_rbac.sql) {
        rules: $rules
        anonymous_role: '"anon"'
        source_hash: ($rules_text | hash sha256)
    }

    for database in [test_template test dbos_system] {
        let url = test-url $database $port
        dbos-migrate $url
        goose-up console $url
        $rbac_sql | run-sql $url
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
}
