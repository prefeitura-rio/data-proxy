use ../chart/files/scripts/lib.nu [quote-literal]
use lib.nu [
    check-result
    checked
    create-roles
    dbos-migrate
    fail
    goose-up
    MIGRATION_ROLES
    make-dirs
    poll
    read-text
    run-sql
    test-url
    write-text
]

const CATALOG = 'pg_data_proxy_catalog'
const CORE_DATABASE = 'pg_data_proxy_core'
const DATABASE = 'pg_data_proxy_regress'
const SCHEMA = 'default__plugin'

# Resolve a path of the test tree.
def test-path [...parts: string]: nothing -> string {
    $env.DEVENV_ROOT | path join plugin tests ...$parts
}

# Resolve a path of the PostgREST suite.
def postgrest-path [...parts: string]: nothing -> string {
    $env.DEVENV_ROOT | path join plugin tests postgrest ...$parts
}

# Run SQL from the pipeline with the plugin client, and return the complete record.
def --wrapped psql-run [url: string, ...flags: string]: string -> record {
    psql --dbname $url --no-psqlrc --quiet --set=ON_ERROR_STOP=1 ...$flags
    | complete
}

# Read one deterministic SQL result without command tags.
def sql-result [url: string, sql: string]: nothing -> string {
    $sql | psql-run $url --tuples-only --no-align | check-result $'SQL probe on ($url)' | str trim
}

# Drop databases of the shared test server, even when sessions still use them.
def drop-databases [...names: string]: nothing -> nothing {
    for name in $names {
        ('DROP DATABASE IF EXISTS ' + $name + ' WITH (FORCE);') | run-sql (test-url postgres $env.TEST_POSTGRES_PORT)
    }
}

# Drop the three databases of the suites.
def cleanup []: nothing -> nothing {
    drop-databases $CORE_DATABASE $DATABASE $CATALOG
}

# Render one template with native minijinja. `macros` holds the macro files with absolute imports.
def render [macros: path, template: path, context: record = {}]: nothing -> string {
    try {
        let text = read-text $template | str replace --all '"postgres/' $'"($macros)/postgres/'

        cd ($template | path dirname)

        $context
        | to json
        | minijinja-cli --strict --autoescape none --format json --template $text '' -
        | complete
        | check-result $'Rendering ($template)'
    } catch {|err|
        fail $'Cannot render ($template): ($err.msg)'
    }
}

# Copy the template macros with absolute imports, because minijinja resolves an import relative to the file.
def write-macros [macros: path]: nothing -> nothing {
    read-text (test-path regress fixtures | path join reference macros.sql)
    | write-text ($macros | path join postgres macros.sql) --force
}

# Create the test bucket on the S3 service, and return the S3 settings of the fixture.
def create-bucket []: nothing -> record {
    let storage = {
        endpoint: $env.TEST_S3_ENDPOINT
        access_key: $env.TEST_S3_ACCESS_KEY
        secret_key: $env.TEST_S3_SECRET_KEY
    }

    let url = $'http://($storage.endpoint)/test-bucket'
    let status = checked 'Checking the plugin test bucket' curl --silent --show-error --head --output /dev/null --write-out '%{http_code}' --aws-sigv4 aws:amz:us-east-1:s3 --user $'($storage.access_key):($storage.secret_key)' $url
    match $status {
        '200' => { }
        '404' => {
            checked 'Creating the plugin test bucket' curl --fail --silent --show-error --aws-sigv4 aws:amz:us-east-1:s3 --user $'($storage.access_key):($storage.secret_key)' --request PUT $url | ignore
        }
        _ => { fail $'Cannot access the plugin test bucket: HTTP ($status)' }
    }
    $storage
}

# Build the application database with production migrations, RBAC and backend publication.
# Return the directory of the rendered fixture files.
def prepare []: nothing -> string {
    let port = $env.TEST_POSTGRES_PORT
    let url = test-url $DATABASE $port
    let catalog = test-url $CATALOG $port
    let fixtures = test-path regress fixtures
    let reference = $fixtures | path join reference
    let output = $env.DEVENV_STATE | path join plugin fixtures
    let macros = $output | path join templates

    make-dirs $output ($output | path join results) ($macros | path join postgres)
    write-macros $macros
    cleanup

    $'CREATE DATABASE ($DATABASE); CREATE DATABASE ($CATALOG);' | run-sql (test-url postgres $port)
    $'CREATE EXTENSION pg_duckdb; ALTER DATABASE ($DATABASE) SET duckdb.unsafe_allow_execution_inside_functions = on; ALTER DATABASE ($DATABASE) SET duckdb.unsafe_allow_mixed_transactions = on;' | run-sql $url

    migrate $url $catalog $macros $output
    'CREATE EXTENSION IF NOT EXISTS pg_data_proxy_duckdb;' | run-sql $url

    "CREATE SCHEMA plugin_reference; CREATE VIEW plugin_reference.meta AS SELECT m.*, m.settings->>'data_path' AS data_path FROM data_proxy.meta m; CREATE VIEW plugin_reference.state AS SELECT * FROM data_proxy.state;" | run-sql $url

    for name in [
        quoting
        snapshot
        coverage
        plan
        response
        scan
        scan_aggregate
        ranges
        generic
    ] {
        (render
            $macros
            ($reference | path join $'($name).sql')
            {schema: plugin_reference}
        ) | run-sql $url
    }

    let context = create-bucket | merge {
        schema: $SCHEMA
        catalog_url: $catalog
        port: $port
        catalog_database: $CATALOG
        data_path: 's3://test-bucket/plugin/'
        literal_probe: "a'b\\c"
    }

    render $macros ($fixtures | path join setup.sql) $context | run-sql $url
    render $macros ($fixtures | path join context.sql) $context | write-text ($output | path join context.sql) --force

    read-text ($output | path join context.sql) | run-sql $url
    read-text (test-path shared fixtures authenticate.sql) | run-sql $url
    create-boundaries $output

    $output
}

# Create the roles, run the migrations, and load the access rules and the application schema.
# The migrations stop at 37 first, because the install test starts from that state.
def migrate [
    url: string
    catalog: string
    macros: path
    output: path
]: nothing -> nothing {
    let root = $env.DEVENV_ROOT
    let fixtures = test-path regress fixtures

    create-roles $url
    dbos-migrate $url

    let roles = {
        AUTH_USER_ROLE: user
        PGUSER: (sql-result $url 'SELECT current_user')
    }

    goose-up console $url --to 37 --roles $roles
    render $macros ($fixtures | path join before_install.sql) | run-sql $url
    goose-up console $url --roles $roles
    goose-up console $url --roles $roles
    let migration = read-text ($root | path join migrations console 00038_pg_data_proxy.sql) | split row '-- +goose Down'
    $migration | first | write-text ($output | path join install_up.sql) --force
    $migration | last | write-text ($output | path join install_down.sql) --force
    render $macros ($fixtures | path join apply_install.sql) {
        up: ($migration | first)
    } | run-sql $url
    goose-up ducklake $catalog

    ('SELECT schemas.add(' + (quote-literal $SCHEMA) + ", 'user');") | run-sql $url
}

# Return distinct free ports by name. The system hands out a released port again, so two calls can return the same one.
def free-ports [...names: string]: nothing -> record {
    mut ports = []

    while ($ports | length) < ($names | length) {
        let candidate = port

        if $candidate not-in $ports {
            $ports = $ports ++ [$candidate]
        }
    }

    $names | zip $ports | into record
}

# Write the publication statements that the application boundary test consumes.
def create-boundaries [output: path]: nothing -> nothing {
    [
        "SELECT plugin_test.publish('cutover');"
        r#'SELECT plugin_test.publish('cutover_merged', '[{"backend":"duckdb","source":"ducklake"},{"backend":"duckdb","source":"ducklake","reference":"rows"}]');'#
    ]
    | str join (char nl)
    | write-text ($output | path join foreign_tables.sql) --force
}

# Run a schedule of the regress tree on the test server.
def --wrapped pg-regress [
    database: string
    schedule: path
    output: path
    connection: record
    ...options: string
]: nothing -> record {
    let tests = test-path regress
    (
        ^$env.PG_REGRESS --host=127.0.0.1 $'--port=($connection.port)' $'--user=($connection.user)' $'--dbname=($database)' ...$options
        $'--inputdir=($tests)' $'--outputdir=($output)' $'--schedule=($tests | path join $schedule)'
    ) | complete
}

# Run concurrent-session specifications through PostgreSQL's isolation runner.
def isolation-tests [connection: record, output: path]: nothing -> nothing {
    let tests = test-path isolation
    let sdk = test-path shared fixtures sdk.sql
    let engine = test-path isolation setup.sql
    with-env {
        PGOPTIONS: $'-c test.sdk_fixture=($sdk) -c test.engine_fixture=($engine) -c test.plugin_root=($env.DEVENV_ROOT)'
        PG_TEST_TIMEOUT_DEFAULT: '10'
        PGPASSWORD: test
    } {
        try {
            (^$env.PG_ISOLATION_REGRESS --host=127.0.0.1 $'--port=($connection.port)' $'--user=($connection.user)' --dbname=pg_data_proxy_isolation
                $'--inputdir=($tests)' $'--outputdir=($output)' $'--schedule=($tests | path join isolation_schedule)')
            | complete | check-regress
        } finally {
            'DROP DATABASE IF EXISTS pg_data_proxy_isolation WITH (FORCE);'
            | run-sql $'postgresql://($connection.user)@127.0.0.1:($connection.port)/postgres'
            'DROP ROLE IF EXISTS engine_remote;'
            | run-sql $'postgresql://($connection.user)@127.0.0.1:($connection.port)/postgres'
        }
    }
}

# Cancel a later native stream fetch on the application fixture.
def streaming-isolation [output: path]: nothing -> record {
    let tests = test-path streaming

    make-dirs $output
    ^$env.PG_ISOLATION_REGRESS --use-existing --host=127.0.0.1 $'--port=($env.TEST_POSTGRES_PORT)' --user=test $'--dbname=($DATABASE)' $'--inputdir=($tests)' $'--outputdir=($output)' $'--schedule=($tests | path join isolation_schedule)'
    | complete
}

# Print pg_regress results before reporting failure.
def check-regress []: record -> nothing {
    let result = $in
    print --no-newline $result.stdout
    if $result.exit_code != 0 {
        print --stderr --no-newline $result.stderr
        fail 'PostgreSQL regressions failed. See the regression.diffs file in the reported output directory.'
    }
}

# Run pg_regress: the runtime stage, then the application stage. Drop the databases at the end.
def "main regress" []: nothing -> nothing {
    cleanup

    let result = try {
        let output = prepare

        with-env {PLUGIN_FIXTURES: $output, PGPASSWORD: test} {
            let connection = {port: $env.TEST_POSTGRES_PORT, user: test}
            let core = pg-regress $CORE_DATABASE runtime_schedule ($output | path join results runtime) $connection --load-extension=pg_duckdb

            if $core.exit_code != 0 {
                $core
            } else {
                let application = pg-regress $DATABASE application_schedule ($output | path join results application) $connection --use-existing

                if $application.exit_code == 0 {
                    streaming-isolation ($output | path join results streaming)
                    | update stdout {|out| $core.stdout + $application.stdout + $out.stdout }
                } else {
                    $application | update stdout {|out| $core.stdout + $out.stdout }
                }
            }
        }
    } finally {
        cleanup
    }

    $result | check-regress
    isolation-tests {port: $env.TEST_POSTGRES_PORT, user: test} ($env.DEVENV_STATE | path join plugin isolation)
}

# Verify pool exhaustion, release the held request and collect the blocked request.
def postgrest-pool-test [variables: list<string>, ...files: string]: nothing -> record {
    let held = hurl --test --max-time 30 ...$variables (postgrest-path config-pool-hold.hurl) | complete
    if $held.exit_code != 0 { return $held }
    job spawn {
        hurl --test --max-time 30 ...$variables (postgrest-path config-pool-blocked.hurl) | complete | job send 0
    } | ignore
    try {
        let exhausted = hurl --test --max-time 30 ...$variables ...$files | complete
        print --no-newline $exhausted.stdout
        print --stderr --no-newline $exhausted.stderr
        if $exhausted.exit_code != 0 { return $exhausted }
    } finally {
        let released = hurl --test --max-time 30 ...$variables (postgrest-path config-pool-release.hurl) | complete
        if $released.exit_code != 0 { fail $released.stderr }
    }
    let resumed = job recv --timeout 15sec
    print --no-newline $resumed.stdout
    print --stderr --no-newline $resumed.stderr
    $resumed
}

# Run component contracts, configuration boundaries and an idempotence pass.
def postgrest-tests [url: string, output: path, selection: string]: nothing -> record {
    let role = 'dp_api'
    let schema = $SCHEMA
    let native = 'http_reference'
    let foreign = 'http_rows'
    read-text (postgrest-path setup.sql)
    | (psql-run
        $url
        --set
        $'http_role=($role)'
        --set
        $'http_schema=($schema)'
        --set
        $'http_foreign=($foreign)'
        --set
        $'http_native=($native)'
    )
    | check-result 'Prepare the HTTP fixtures'
    | ignore
    let baseline_timeout = sql-result $url 'SELECT timeout_before FROM http_control.settings'
    let tokens = try {
        read-text (postgrest-path sign.sql)
        | (psql-run
            $url
            --set
            $'http_role=($role)'
            --tuples-only
            --no-align
        )
        | check-result 'Sign HTTP identities'
        | from json
    } catch {|err| fail $'Invalid fixture token response: ($err.msg)' }
    let token_variables = $tokens | items {|subject, token| [--variable $'token_($subject)=($token)'] } | flatten
    let authenticator_url = $url | url parse | update username http_authenticator | update password '' | url join
    let variants = [
        {
            name: default
            settings: {}
        }
        {
            name: prepared
            settings: {PGRST_DB_PREPARED_STATEMENTS: 'true'}
        }
        {
            name: noagg
            settings: {PGRST_DB_AGGREGATES_ENABLED: 'false'}
        }
        {
            name: noplan
            settings: {PGRST_DB_PLAN_ENABLED: 'false'}
        }
        {
            name: tx
            settings: {PGRST_DB_TX_END: rollback-allow-override}
        }
        {
            name: ignorepriv
            settings: {PGRST_OPENAPI_MODE: ignore-privileges}
        }
        {
            name: noopenapi
            settings: {PGRST_OPENAPI_MODE: disabled}
        }
        {
            name: lifecycle
            settings: {PGRST_INTERNAL_SCHEMA_CACHE_QUERY_SLEEP: '250'}
        }
        {
            name: pool
            settings: {PGRST_DB_POOL_ACQUISITION_TIMEOUT: '1'}
        }
    ] | where $selection == all or name == $selection
    if ($variants | is-empty) { fail $'Unknown HTTP variant: ($selection)' }
    for variant in $variants {
        let ports = free-ports http admin control
        let http_port = $ports.http
        let admin_port = $ports.admin
        let control_port = $ports.control
        let control_url = $url | url parse | update username http_control_authenticator | update password '' | url join
        let control_job = if $variant.name in [lifecycle pool] {
            job spawn {
                with-env {
                    PGRST_DB_URI: $control_url
                    PGRST_SERVER_HOST: 127.0.0.1
                    PGRST_SERVER_PORT: ($control_port | into string)
                    PGRST_DB_SCHEMAS: http_control
                    PGRST_DB_ANON_ROLE: http_controller
                    PGRST_DB_PRE_REQUEST: ''
                    PGRST_DB_POOL: '1'
                    PGRST_DB_CONFIG: 'false'
                    PGRST_DB_TX_END: commit
                    PGRST_JWT_SECRET: plugin-http-test-secret-32-bytes!!
                } { postgrest out+err> ($output | path join $'control-($variant.name).log') }
            }
        } else { null }
        let settings = {
            PGRST_DB_URI: $authenticator_url
            PGRST_SERVER_HOST: 127.0.0.1
            PGRST_SERVER_PORT: ($http_port | into string)
            PGRST_ADMIN_SERVER_HOST: 127.0.0.1
            PGRST_ADMIN_SERVER_PORT: ($admin_port | into string)
            PGRST_DB_SCHEMAS: $'($SCHEMA),api,http_alternate'
            PGRST_DB_ANON_ROLE: $role
            PGRST_DB_PRE_REQUEST: http_control.pre_request
            PGRST_DB_POOL: '1'
            PGRST_DB_PREPARED_STATEMENTS: 'false'
            PGRST_DB_MAX_ROWS: '1000'
            PGRST_DB_AGGREGATES_ENABLED: 'true'
            PGRST_DB_PLAN_ENABLED: 'true'
            PGRST_DB_CHANNEL_ENABLED: 'true'
            PGRST_DB_CHANNEL: pgrst
            PGRST_DB_CONFIG: 'true'
            PGRST_DB_TX_END: commit
            PGRST_OPENAPI_MODE: follow-privileges
            PGRST_JWT_AUD: plugin-tests
            PGRST_JWT_SECRET: plugin-http-test-secret-32-bytes!!
        } | merge $variant.settings
        let postgrest = job spawn {
            with-env $settings { postgrest out+err> ($output | path join $'postgrest-($variant.name).log') }
        }
        try {
            let ready = poll {|| try { http get $'http://127.0.0.1:($admin_port)/ready' | ignore; true } catch { false } } {interval: 100ms, max_attempts: 200}
            if not $ready { fail $'PostgREST ($variant.name) did not become ready. See ($output)' }
            if $control_job != null {
                let control_ready = poll {|| try { http get $'http://127.0.0.1:($control_port)/' | ignore; true } catch { false } } {interval: 100ms, max_attempts: 100}
                if not $control_ready { fail 'HTTP control server did not become ready' }
            }
            let variables = [
                --variable
                $'host=127.0.0.1:($http_port)'
                --variable
                $'admin=127.0.0.1:($admin_port)'
                --variable
                $'native=($native)'
                --variable
                $'foreign=($foreign)'
                --variable
                $'schema=($schema)'
                --variable
                $'role=($role)'
                --variable
                $'control=127.0.0.1:($control_port)'
                --variable
                $'baseline_timeout=($baseline_timeout)'
                ...$token_variables
            ]
            let full = $variant.name in [default prepared]
            let files = if $full {
                glob (postgrest-path '*.hurl') | where not (($it | path basename) | str starts-with config-) | sort
            } else {
                [
                    (postgrest-path $'config-($variant.name).hurl')
                ]
            }
            if $variant.name == pool {
                let result = postgrest-pool-test $variables ...$files
                if $result.exit_code != 0 { return $result }
                continue
            }
            let passes = if $full or $variant.name == lifecycle { 2 } else { 1 }
            for pass in 1..$passes {
                print $'PostgREST / ($variant.name) / pass ($pass)'
                let result = hurl --test --max-time 30 ...$variables ...$files | complete
                print --no-newline $result.stdout
                print --stderr --no-newline $result.stderr
                if $result.exit_code != 0 { return $result }
            }
            if $variant.name == prepared {
                let result = hurl --test --max-time 30 ...$variables (postgrest-path config-prepared.hurl) | complete
                print --no-newline $result.stdout
                print --stderr --no-newline $result.stderr
                if $result.exit_code != 0 { return $result }
            }
        } finally {
            job kill $postgrest
            if $control_job != null {
                job kill $control_job
                "SELECT http_control.change('reset'); SELECT http_control.change('repair_cache');" | run-sql $url
            }
        }
    }
    {exit_code: 0, stdout: '', stderr: ''}
}

# Test PostgREST compatibility on the server with the core and every plugin loaded.
def "main postgrest" [
    --variant: string = all # The PostgREST configuration variant to run
]: nothing -> nothing {
    let output = prepare
    let result = try {
        let url = test-url $DATABASE $env.TEST_POSTGRES_PORT

        postgrest-tests $url $output $variant
    } finally { cleanup }

    print --no-newline $result.stdout
    print --stderr --no-newline $result.stderr
    if $result.exit_code != 0 { fail 'PostgREST tests failed. See the reported PostgREST and Hurl logs.' }
}

# Show the plugin check commands.
def main []: nothing -> nothing {
    help main
}

# Lint the extension definitions and the authorized request query from its canonical migration.
def "main lint-sql" []: nothing -> nothing {
    uv run --frozen --project sync sqlfluff lint --dialect postgres --templater raw ...(
        glob 'plugin/*.sql' | append (glob 'plugin/extensions/*/*.sql')
    ) | complete | check-result 'Extension SQL lint' | ignore
    read-text ($env.DEVENV_ROOT | path join migrations console 00057_backend_read_path.sql)
    | split row '$requests$'
    | get 1
    | str trim --left
    | uv run --frozen --project sync sqlfluff lint --dialect postgres --templater raw -
    | complete | check-result 'Backend request SQL lint' | ignore
}
