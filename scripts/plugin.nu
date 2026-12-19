use lib.nu [
    check-result
    checked
    dbos-migrate
    fail
    goose-up
    MIGRATION_ROLES
    make-dirs
    poll
    read-text
    render-template
    run-sql
    test-url
    write-text
]

const CATALOG = 'pg_data_proxy_catalog'
const CORE_DATABASE = 'pg_data_proxy_core'
const DATABASE = 'pg_data_proxy_regress'
const SCHEMA = 'default__plugin'

# Resolve a component's test tree. Shared fixtures contain no engine implementation.
def test-path [component: string, ...parts: string]: nothing -> string {
    let directory = match $component {
        core => 'core'
        duckdb => 'duckdb'
        shared => 'shared'
        _ => { fail $'Unknown plugin component: ($component)' }
    }
    $env.DEVENV_ROOT | path join plugin tests $directory ...$parts
}

# Run SQL from the pipeline with the plugin client, and return the complete record.
def --wrapped psql-run [url: string, ...flags: string]: string -> record {
    ^($env.PLUGIN_POSTGRES_BIN | path join psql) --dbname $url --no-psqlrc --quiet --set=ON_ERROR_STOP=1 ...$flags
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

# Drop only the three databases of this component.
def cleanup []: nothing -> nothing {
    drop-databases $CORE_DATABASE $DATABASE $CATALOG
}

# Fail when the server log shows a crash. Ordinary SQL errors are fine.
def check-log [log: path]: nothing -> nothing {
    let crashes = read-text $log | lines | where $it =~ '(?i)(terminated by signal|terminating any other active server processes|PANIC:|segmentation fault)'

    if ($crashes | is-not-empty) { fail $'PostgreSQL backend crash: ($crashes | str join (char nl))' }
}

# Render one template with native minijinja. `macros` holds the macro files with absolute imports.
def render [macros: path, template: path, context: record = {}]: nothing -> string {
    try {
        let text = read-text $template | str replace --all '"postgres/' $'"($macros)/postgres/'

        cd ($env.DEVENV_ROOT | path join sync src sync templates)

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
def write-macros [templates: path, macros: path]: nothing -> nothing {
    for name in [postgres/macros.sql postgres/views/macros.sql] {
        read-text ($templates | path join $name)
        | str replace --all '"postgres/' $'"($macros)/postgres/'
        | write-text ($macros | path join $name) --force
    }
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
    let root = $env.DEVENV_ROOT
    let port = $env.TEST_POSTGRES_PORT
    let url = test-url $DATABASE $port
    let catalog = test-url $CATALOG $port
    let templates = $root | path join sync src sync templates
    let views = $templates | path join postgres views
    let fixtures = test-path duckdb regress fixtures
    let output = $env.DEVENV_STATE | path join plugin fixtures
    let macros = $output | path join templates

    make-dirs $output ($output | path join results) ($macros | path join postgres views)
    write-macros $templates $macros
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
            ($views | path join routing $'($name).sql')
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
    --core
]: nothing -> nothing {
    let root = $env.DEVENV_ROOT
    let chart = $root | path join chart files templates postgres
    let fixtures = test-path duckdb regress fixtures
    let rules_text = read-text ($root | path join chart files config rbac.toml)
    let rules = try {
        $rules_text | from toml
    } catch {|err|
        fail $'Cannot parse rbac.toml: ($err.msg)'
    }

    render-template ($chart | path join create_roles.sql) {
        roles: ($rules.roles | get name | prepend [user duckdb] | each {|name| $"E'($name)'" } | str join ', ')
        baseline_role: "'user'"
        anonymous_role: "'anon'"
        serving_role: "'serving'"
        serving_password: "'test'"
        signer_role: "'migration_signer'"
        signer_password: "'test'"
    } | run-sql $url

    dbos-migrate $url

    let roles = {AUTH_USER_ROLE: user, PGUSER: (sql-result $url 'SELECT current_user')}

    if $core {
        # The core fixture substitutes only migration 1's engine installation.
        # All platform migrations from 2 through 61 run unchanged.
        with-env ($MIGRATION_ROLES | merge $roles) {
            checked 'Bootstrap native core prerequisites' goose -dir (test-path core regress fixtures migrations) postgres $url up | ignore
        }
        goose-up console $url --to 61 --roles $roles
    } else {
        goose-up console $url --to 37 --roles $roles
        render $macros ($fixtures | path join before_install.sql) | run-sql $url
        goose-up console $url --roles $roles
        goose-up console $url --roles $roles
        let migration = read-text ($root | path join migrations console 00038_pg_data_proxy.sql) | split row '-- +goose Down'
        $migration | first | write-text ($output | path join install_up.sql) --force
        $migration | last | write-text ($output | path join install_down.sql) --force
        render $macros ($fixtures | path join apply_install.sql) {up: ($migration | first)} | run-sql $url
        goose-up ducklake $catalog
    }

    render-template ($chart | path join load_rbac.sql) {
        rules: $rules
        anonymous_role: '"anon"'
        source_hash: ($rules_text | hash sha256)
    } | run-sql $url

    render-template ($chart | path join create_schema.sql) {schema: $SCHEMA, user_role: '"user"'} | run-sql $url
}

# Write the publication statements that the application boundary test consumes.
def create-boundaries [output: path]: nothing -> nothing {
    [
        "SELECT plugin_test.publish('cutover');"
        r#'SELECT plugin_test.publish('cutover_merged', '[{"backend":"duckdb","source":"ducklake"},{"backend":"reference"}]');'#
    ]
    | str join (char nl)
    | write-text ($output | path join foreign_tables.sql) --force
}

# Run a component's schedule on the supplied disposable PostgreSQL instance.
def --wrapped pg-regress [
    component: string
    database: string
    schedule: path
    output: path
    connection: record
    ...options: string
]: nothing -> record {
    let tests = test-path $component regress
    (
        ^$env.PG_REGRESS --host=127.0.0.1 $'--port=($connection.port)' $'--user=($connection.user)' $'--dbname=($database)' ...$options
        $'--inputdir=($tests)' $'--outputdir=($output)' $'--schedule=($tests | path join $schedule)'
    ) | complete
}

# Run concurrent-session specifications through PostgreSQL's isolation runner.
def isolation-tests [component: string, connection: record, output: path]: nothing -> nothing {
    let tests = test-path $component isolation
    let sdk = test-path shared fixtures sdk.sql
    let engine = test-path duckdb isolation setup.sql
    with-env {
        PGOPTIONS: $'-c test.sdk_fixture=($sdk) -c test.engine_fixture=($engine)'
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
            if $component == duckdb {
                'DROP ROLE IF EXISTS engine_remote;'
                | run-sql $'postgresql://($connection.user)@127.0.0.1:($connection.port)/postgres'
            }
        }
    }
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

# Run core SDK and platform integration cases with no engine library installed.
def core-regress []: nothing -> nothing {
    let output = mktemp --directory --tmpdir-path $env.DEVENV_STATE plugin-core.XXXXXX
    let server = new-server $output postgres
    let migration = read-text ($env.DEVENV_ROOT | path join migrations console 00038_pg_data_proxy.sql) | split row '-- +goose Down'
    $migration | first | write-text ($output | path join up.sql) --force
    $migration | last | write-text ($output | path join down.sql) --force
    init-server $server
    start-server $server
    try {
        let connection = {port: $server.port, user: plugin_test}
        with-env {PLUGIN_MIGRATION_DIR: $output} {
            pg-regress core $CORE_DATABASE parallel_schedule ($output | path join sdk) $connection | check-regress
        }
        isolation-tests core $connection ($output | path join isolation)
        let templates = $env.DEVENV_ROOT | path join sync src sync templates
        let macros = $output | path join templates
        make-dirs ($macros | path join postgres views)
        write-macros $templates $macros
        migrate $server.url '' $macros $output --core
        read-text (test-path core regress fixtures setup.sql) | run-sql $server.url
        read-text (test-path shared fixtures authenticate.sql) | run-sql $server.url
        pg-regress core postgres application_schedule ($output | path join application) $connection --use-existing | check-regress
    } finally {
        stop-server $server | ignore
        rm --recursive --force $server.data
    }
    check-log $server.log
}

# Describe a throwaway server under the output directory. A server record holds data, log, port and url.
def new-server [output: path, name: path]: nothing -> record {
    let port = port | into string

    {
        data: ($output | path join $name)
        log: ($output | path join $'($name).log')
        port: $port
        url: $'postgresql://plugin_test@127.0.0.1:($port)/postgres'
    }
}

# Create the data directory of a throwaway server.
def init-server [server: record]: nothing -> nothing {
    checked 'Initializing a server' ($env.PLUGIN_POSTGRES_BIN | path join initdb) --pgdata $server.data --username plugin_test --auth trust --encoding UTF8 --no-locale | ignore
}

# Start a disposable PostgreSQL instance.
def start-server [server: record]: nothing -> nothing {
    checked 'Starting a server' ($env.PLUGIN_POSTGRES_BIN | path join pg_ctl) --pgdata $server.data --log $server.log --options $"-p ($server.port) -h 127.0.0.1 -k '' -c timezone=UTC -c log_timezone=UTC" --wait start | ignore
}

# Stop a server quickly. Return the record of the command, so a caller may ignore a server that is not running.
def stop-server [server: record]: nothing -> record {
    ^($env.PLUGIN_POSTGRES_BIN | path join pg_ctl) --pgdata $server.data --mode fast --wait stop | complete
}

# Build the disposable fixture and keep it for inspection.
def "main prepare" [component: string]: nothing -> nothing {
    if $component != 'duckdb' { fail 'Persistent fixtures belong to the DuckDB suite. Core tests create their own server.' }
    prepare | ignore
}

# Run pg_regress: the core stage, then the application stage. Drop the databases at the end.
def "main regress" [component: string]: nothing -> nothing {
    if $component == core { core-regress; return }
    test-path $component | ignore
    cleanup

    let result = try {
        let output = prepare

        with-env {PLUGIN_FIXTURES: $output, PGPASSWORD: test} {
            let connection = {port: $env.TEST_POSTGRES_PORT, user: test}
            let core = pg-regress duckdb $CORE_DATABASE runtime_schedule ($output | path join results runtime) $connection --load-extension=pg_duckdb

            if $core.exit_code != 0 {
                $core
            } else {
                pg-regress duckdb $DATABASE application_schedule ($output | path join results application) $connection --use-existing
                | update stdout {|out| $core.stdout + $out.stdout }
            }
        }
    } finally {
        cleanup
    }

    $result | check-regress
    isolation-tests duckdb {port: $env.TEST_POSTGRES_PORT, user: test} ($env.DEVENV_STATE | path join plugin isolation)
}

# Run component contracts, configuration boundaries and an idempotence pass.
def postgrest-tests [component: string, url: string, output: path, selection: string]: nothing -> record {
    let tests = test-path $component postgrest
    let role = if $component == duckdb { 'dp_api' } else { 'plugin_http' }
    let schema = if $component == duckdb { $SCHEMA } else { 'api' }
    let native = if $component == duckdb { 'http_reference' } else { 'reference' }
    let foreign = if $component == duckdb { 'http_rows' } else { 'rows' }
    read-text (test-path shared postgrest setup.sql)
    | psql-run $url --set $'http_role=($role)' --set $'http_schema=($schema)' --set $'http_foreign=($foreign)' --set $'http_native=($native)'
    | check-result 'Prepare shared HTTP contracts' | ignore
    read-text (test-path shared postgrest contracts.sql)
    | psql-run $url --set $'http_role=($role)' --set $'http_schema=($schema)' --set $'http_foreign=($foreign)' --set $'http_native=($native)'
    | check-result 'Prepare extended HTTP contracts' | ignore
    read-text (test-path shared postgrest control.sql)
    | psql-run $url --set $'http_role=($role)' --set $'http_schema=($schema)'
    | check-result 'Prepare owned HTTP controls' | ignore
    let baseline_timeout = sql-result $url 'SELECT timeout_before FROM http_control.settings'
    let tokens = try {
        read-text (test-path shared postgrest sign.sql)
        | psql-run $url --set $'http_role=($role)' --tuples-only --no-align | check-result 'Sign HTTP identities' | from json
    } catch {|err| fail $'Invalid fixture token response: ($err.msg)' }
    let token_variables = $tokens | items {|subject, token| [--variable $'token_($subject)=($token)'] } | flatten
    let authenticator_url = $url | url parse | update username http_authenticator | update password '' | url join
    let variants = [
        {name: default, settings: {}}
        {name: prepared, settings: {PGRST_DB_PREPARED_STATEMENTS: 'true'}}
        {name: noagg, settings: {PGRST_DB_AGGREGATES_ENABLED: 'false'}}
        {name: noplan, settings: {PGRST_DB_PLAN_ENABLED: 'false'}}
        {name: tx, settings: {PGRST_DB_TX_END: rollback-allow-override}}
        {name: txfixed, settings: {PGRST_DB_TX_END: commit}}
        {name: ignorepriv, settings: {PGRST_OPENAPI_MODE: ignore-privileges}}
        {name: noopenapi, settings: {PGRST_OPENAPI_MODE: disabled}}
        {name: lifecycle, settings: {PGRST_INTERNAL_SCHEMA_CACHE_QUERY_SLEEP: '250'}}
        {name: pool, settings: {PGRST_DB_POOL_ACQUISITION_TIMEOUT: '1'}}
    ] | where {|item| $selection == all or $item.name == $selection }
    if ($variants | is-empty) { fail $'Unknown HTTP variant: ($selection)' }
    for variant in $variants {
        let http_port = port
        let admin_port = port
        let control_port = port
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
            PGRST_DB_SCHEMAS: (if $component == duckdb { $'($SCHEMA),api,http_alternate' } else { 'api,http_alternate' })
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
                --variable $'host=127.0.0.1:($http_port)'
                --variable $'admin=127.0.0.1:($admin_port)'
                --variable $'native=($native)' --variable $'foreign=($foreign)'
                --variable $'schema=($schema)' --variable $'role=($role)'
                --variable $'control=127.0.0.1:($control_port)' --variable $'baseline_timeout=($baseline_timeout)'
                ...$token_variables
            ]
            let full = $variant.name in [default prepared]
            let files = if $full {
                glob ($tests | path join '*.hurl') | append (glob (test-path shared postgrest '*.hurl')) | sort
            } else { [ (test-path shared postgrest config $'($variant.name).hurl') ] }
            if $variant.name == pool {
                let held = hurl --test --max-time 30 ...$variables (test-path shared postgrest config pool-hold.hurl) | complete
                if $held.exit_code != 0 { return $held }
                job spawn {
                    hurl --test --max-time 30 ...$variables (test-path shared postgrest config pool-blocked.hurl) | complete | job send 0
                } | ignore
                try {
                    let exhausted = hurl --test --max-time 30 ...$variables ...$files | complete
                    print --no-newline $exhausted.stdout
                    print --stderr --no-newline $exhausted.stderr
                    if $exhausted.exit_code != 0 { return $exhausted }
                } finally {
                    let released = hurl --test --max-time 30 ...$variables (test-path shared postgrest config pool-release.hurl) | complete
                    if $released.exit_code != 0 { fail $released.stderr }
                }
                let resumed = job recv --timeout 15sec
                print --no-newline $resumed.stdout
                print --stderr --no-newline $resumed.stderr
                if $resumed.exit_code != 0 { return $resumed }
                continue
            }
            let passes = if $full or $variant.name == lifecycle { 2 } else { 1 }
            for pass in 1..$passes {
                print $'HTTP ($component) / ($variant.name) / pass ($pass)'
                let result = hurl --test --max-time 30 ...$variables ...$files | complete
                print --no-newline $result.stdout
                print --stderr --no-newline $result.stderr
                if $result.exit_code != 0 { return $result }
            }
            if $variant.name == prepared {
                let result = hurl --test --max-time 30 ...$variables (test-path shared postgrest config prepared.hurl) | complete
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

# Test each component through PostgREST without sharing a database between suites.
def "main http" [component: string, --variant: string = all]: nothing -> nothing {
    test-path $component | ignore
    let result = if $component == duckdb {
        let output = prepare
        try {
            let url = test-url $DATABASE $env.TEST_POSTGRES_PORT
            read-text (test-path duckdb postgrest setup.sql) | run-sql $url
            postgrest-tests duckdb $url $output $variant
        } finally { cleanup }
    } else {
        let output = mktemp --directory --tmpdir-path $env.DEVENV_STATE plugin-core-http.XXXXXX
        let server = new-server $output postgres
        init-server $server
        start-server $server
        try {
            'CREATE EXTENSION pg_data_proxy;' | run-sql $server.url
            read-text (test-path shared fixtures sdk.sql) | run-sql $server.url
            read-text (test-path core postgrest setup.sql) | run-sql $server.url
            postgrest-tests core $server.url $output $variant
        } finally {
            stop-server $server | ignore
            rm --recursive --force $server.data
            check-log $server.log
        }
    }
    print --no-newline $result.stdout
    print --stderr --no-newline $result.stderr
    if $result.exit_code != 0 { fail 'HTTP component tests failed. See the reported PostgREST and Hurl logs.' }
}

# Show the plugin check commands.
def main []: nothing -> nothing {
    help main
}
