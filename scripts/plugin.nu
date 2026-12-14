use std/assert
use lib.nu [
    check-result
    checked
    dbos-migrate
    fail
    goose-up
    make-dirs
    poll
    read-text
    render-template
    run-sql
    test-url
    write-text
]

const CANCEL_DATABASE = 'pg_data_proxy_cancel'
const CANCEL_DEADLINE = 10sec
const CATALOG = 'pg_data_proxy_catalog'
const CORE_DATABASE = 'pg_data_proxy_core'
const DATABASE = 'pg_data_proxy_regress'
const SCHEMA = 'default__plugin'
const SLOW_SCAN = '/* cancel-probe */ SELECT count(*) FROM public.cancel_rows'

# Join a path under plugin/tests/regress.
def regress-path [...parts: string]: nothing -> string {
    $env.DEVENV_ROOT | path join plugin tests regress ...$parts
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

# Run one SQL probe and parse its single JSON result.
def sql-json [url: string, sql: string]: nothing -> oneof<record, list<any>> {
    try {
        sql-result $url $sql | from json
    } catch {|err|
        fail $'The SQL probe on ($url) did not return JSON: ($err.msg)'
    }
}

# Drop databases of the shared test server, even when sessions still use them.
def drop-databases [...names: string]: nothing -> nothing {
    $names
    | each {|name| $'DROP DATABASE IF EXISTS ($name) WITH (FORCE);' }
    | str join ' '
    | run-sql (test-url postgres $env.TEST_POSTGRES_PORT)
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

    checked 'Creating the plugin test bucket' curl --fail --silent --show-error --aws-sigv4 aws:amz:us-east-1:s3 --user $'($storage.access_key):($storage.secret_key)' --request PUT $'http://($storage.endpoint)/test-bucket' | ignore

    $storage
}

# Build the application database like production: roles, RBAC, migrations, DuckLake readers.
# Return the directory of the rendered fixture files.
def prepare []: nothing -> string {
    let root = $env.DEVENV_ROOT
    let port = $env.TEST_POSTGRES_PORT
    let url = test-url $DATABASE $port
    let catalog = test-url $CATALOG $port
    let templates = $root | path join sync src sync templates
    let views = $templates | path join postgres views
    let fixtures = regress-path fixtures
    let output = $env.DEVENV_STATE | path join plugin fixtures
    let macros = $output | path join templates

    make-dirs $output ($output | path join results) ($macros | path join postgres views)
    write-macros $templates $macros
    cleanup

    $'CREATE DATABASE ($DATABASE); CREATE DATABASE ($CATALOG);' | run-sql (test-url postgres $port)
    $'CREATE EXTENSION pg_duckdb; ALTER DATABASE ($DATABASE) SET duckdb.unsafe_allow_execution_inside_functions = on; ALTER DATABASE ($DATABASE) SET duckdb.unsafe_allow_mixed_transactions = on;' | run-sql $url

    migrate $url $catalog $macros $output

    checked 'Installing the test backend library' podman cp $env.PLUGIN_TEST_BACKEND $'($env.TEST_POSTGRES_CONTAINER):/tmp/pg_data_proxy_test_backend.so' | ignore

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
            {schema: data_proxy}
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

    create-readers $url $macros $context.data_path $output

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
    let chart = $root | path join chart files templates postgres
    let fixtures = regress-path fixtures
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

    let roles = {AUTH_USER_ROLE: user}

    goose-up console $url --to 37 --roles $roles

    render $macros ($fixtures | path join before_install.sql) | run-sql $url

    # The second run checks that a repeated migration changes nothing.
    goose-up console $url --roles $roles
    goose-up console $url --roles $roles

    let migration = read-text ($root | path join migrations console 00038_pg_data_proxy.sql) | split row '-- +goose Down'

    $migration | first | write-text ($output | path join install_up.sql) --force
    $migration | last | write-text ($output | path join install_down.sql) --force

    render $macros ($fixtures | path join apply_install.sql) {
        up: ($migration | first)
    } | run-sql $url

    goose-up ducklake $catalog

    render-template ($chart | path join load_rbac.sql) {
        rules: $rules
        anonymous_role: '"anon"'
        source_hash: ($rules_text | hash sha256)
    } | run-sql $url

    render-template ($chart | path join create_schema.sql) {schema: $SCHEMA, user_role: '"user"'} | run-sql $url
}

# Create the readers for one source, a partial source, and a merged source with a fallback.
# Also render the two cutover foreign tables to a file for the cutover test.
def create-readers [
    url: string
    macros: path
    data_path: string
    output: path
]: nothing -> nothing {
    let templates = $env.DEVENV_ROOT | path join sync src sync templates
    let views = $templates | path join postgres views
    let columns_file = regress-path fixtures columns.json

    let common = {
        schema: $SCHEMA
        schema_literal: $"E'($SCHEMA)'"
        scope_path: "'default.plugin.rows'"
        app_schema: data_proxy
        function_name: read_plugin
        dl_function: rows_dl_fn
        duckdb_view: dl_default__plugin_rows
        columns: (
            try { open $columns_file } catch {|err| fail $'Cannot read columns.json: ($err.msg)' }
        )
        filter_columns: r#'E'{"id":"bigint","flag":"boolean","name":"text","amount":"numeric","payload":null,"stamp":"timestamp"}''#
        claim_setting: "'app.claim_sub'"
        rls_mappings: r#'E'[{"col":"id","ut":"id","ty":"BIGINT","grp":null}]''#
        source_table: "'p.default__plugin.rows'"
        fallback_sources: []
        user_role: '"user"'
        source_expression: '"dl_default__plugin".rows'
        metadata_schema: $SCHEMA
        data_path: $data_path
    }

    let merged = $common | merge {
        dl_function: rows_partial_dl_fn
        fallback_sources: [
            {name: fallback, function: rows_fallback, view: fallback_default__plugin_rows}
        ]
    }

    let partial = {
        function_name: rows_partial_dl_fn
        source_expression: '"dl_default__plugin".rows_partial'
    }

    let readers = [
        {
            file: ducklake.sql
            inputs: ($common | merge {function_name: rows_dl_fn})
        }
        {
            file: ducklake.sql
            inputs: ($common | merge $partial)
        }
        {file: create_executor.sql, inputs: $common}
        {
            file: create_aggregate.sql
            inputs: ($common | merge {function_name: agg_plugin})
        }
        {
            file: create_executor.sql
            inputs: ($merged | merge {function_name: read_plugin_merged})
        }
        {
            file: create_aggregate.sql
            inputs: ($merged | merge {function_name: agg_plugin_merged})
        }
    ]

    for reader in $readers {
        render $macros ($views | path join $reader.file) $reader.inputs | run-sql $url
    }

    (render
        $macros
        ($templates | path join postgres create_snapshot.sql)
        ($common | merge {function_name: snapshot})
    ) | run-sql $url

    let declarations = [
        'id bigint'
        'flag boolean'
        'name text'
        'amount numeric'
        'payload jsonb'
        'stamp timestamp'
    ]

    [
        {
            view_name: cutover
            scan_reader: "'data_proxy.read_plugin'"
            aggregate_reader: "'data_proxy.agg_plugin'"
            pushdown: 'true'
        }
        {
            view_name: cutover_merged
            scan_reader: "'data_proxy.read_plugin_merged'"
            aggregate_reader: "'data_proxy.agg_plugin_merged'"
            pushdown: 'false'
        }
    ]
    | each {|table|
        render $macros ($views | path join create_foreign_table.sql) ($table | merge {schema: $SCHEMA, declarations: $declarations})
    }
    | str join ';'
    | write-text ($output | path join foreign_tables.sql) --force
}

# Run pg_regress on one database and schedule, and return the complete record.
def --wrapped pg-regress [
    database: string
    schedule: path
    output: path
    ...options: string
]: nothing -> record {
    let tests = regress-path

    (
        ^$env.PG_REGRESS --host=127.0.0.1 $'--port=($env.TEST_POSTGRES_PORT)' --user=test $'--dbname=($database)' ...$options
        $'--inputdir=($tests)' $'--outputdir=($output)' $'--schedule=($tests | path join $schedule)'
    ) | complete
}

# Start one statement in a background job. The job sends the psql record to the main job.
def start-slow-scan [url: string, statement: string]: nothing -> int {
    job spawn {
        $statement | psql-run $url --tuples-only | job send 0
    } | into int
}

# The SQL that selects active sessions of the cancel database, with an extra condition.
def active-sessions [select: string, condition: string = 'true']: nothing -> string {
    $"SELECT ($select) FROM pg_stat_activity WHERE datname = '($CANCEL_DATABASE)' AND state = 'active' AND ($condition) AND pid <> pg_backend_pid\(\)"
}

# Wait for the one active slow scan, and return its backend pid. Give DuckDB time to start, so the signal reaches the engine.
def slow-scan-pid [url: string]: nothing -> int {
    let query = active-sessions pid "query LIKE '%cancel-probe%'"
    let ready = poll {|| (sql-result $url $query | is-not-empty) } {interval: 100ms, max_attempts: 100}

    if not $ready { fail 'The slow scan did not start' }

    sleep 1sec

    sql-result $url $query | into int
}

# Run the cancel case: start the slow scan, cancel it, and require the scan to end within the deadline.
def cancel-case [url: string, admin: string]: nothing -> record {
    start-slow-scan $url $SLOW_SCAN | ignore

    let pid = slow-scan-pid $admin
    let started = date now

    sql-result $admin $"SELECT pg_cancel_backend\(($pid)\)" | ignore

    let result = try { job recv --timeout $CANCEL_DEADLINE } catch {
        let state = sql-result $admin $"SELECT concat_ws\(' ', state, wait_event_type, wait_event\) FROM pg_stat_activity WHERE pid = ($pid)"

        fail $'The scan of backend ($pid) ignored pg_cancel_backend for ($CANCEL_DEADLINE). It reports: ($state)'
    }

    {
        pid: $pid
        seconds: ((date now) - $started)
        result: $result
    }
}

# Run the slow scan under a 2 s statement_timeout, and require it to end within the deadline after that.
def timeout-case [url: string]: nothing -> record {
    let started = date now

    start-slow-scan $url ("SET statement_timeout = '2s'; " + $SLOW_SCAN) | ignore

    let result = try { job recv --timeout ($CANCEL_DEADLINE + 2sec) } catch { fail $'The scan ignored statement_timeout for ($CANCEL_DEADLINE) after 2sec' }

    {
        seconds: ((date now) - $started)
        result: $result
    }
}

# Require a fast, correct scan on a new connection, which shows that the server and the extension still work.
def assert-usable [url: string]: nothing -> nothing {
    assert equal (sql-result $url 'SELECT count(*) FROM public.cancel_ok') '1' 'The scan failed after the cancel'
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

# Start a server, or restart it when it already runs.
def start-server [server: record, --restart]: nothing -> nothing {
    let pg_ctl = $env.PLUGIN_POSTGRES_BIN | path join pg_ctl

    if $restart {
        checked 'Restarting a server' $pg_ctl --pgdata $server.data --log $server.log --mode fast --wait restart | ignore
    } else {
        checked 'Starting a server' $pg_ctl --pgdata $server.data --log $server.log --options $"-p ($server.port) -h 127.0.0.1 -k ''" --wait start | ignore
    }
}

# Stop a server quickly. Return the record of the command, so a caller may ignore a server that is not running.
def stop-server [server: record]: nothing -> record {
    ^($env.PLUGIN_POSTGRES_BIN | path join pg_ctl) --pgdata $server.data --mode fast --wait stop | complete
}

# Wait for the standby to replay the WAL position of the primary.
def wait-replay [primary: record, standby: record]: nothing -> nothing {
    let lsn = sql-result $primary.url 'SELECT pg_current_wal_lsn()'
    let query = "SELECT coalesce(pg_last_wal_replay_lsn() >= '" + $lsn + "'::pg_lsn,false)"
    let ready = poll {|| (sql-result $standby.url $query) == t } {interval: 100ms, max_attempts: 200}

    assert $ready $'Standby did not replay WAL through ($lsn)'
}

# Require the serving layer to keep its relation kind, rows, owner and grants.
# The kind is v for the legacy view and f for the plugin foreign table.
def assert-serving [server: record, kind: string, baseline: record]: nothing -> nothing {
    let url = $server.url

    assert equal (
        sql-result $url "SELECT relkind FROM pg_class WHERE oid='api.rows'::regclass"
    ) $kind

    assert equal (sql-json $url 'SELECT plugin_rollout.snapshot()') $baseline $'The serving snapshot changed on ($url)'

    for role in [rollout_request rollout_auditor] {
        let query = $'SET ROLE ($role); ' + 'SELECT jsonb_agg(to_jsonb(r) ORDER BY id) FROM api.rows r'

        assert equal (sql-json $url $query) $baseline.rows $'($role) cannot read the expected rows'
    }

    let plan = sql-json $url 'EXPLAIN (FORMAT JSON) SELECT * FROM api.rows' | first

    if $kind == f {
        assert equal ($plan | get Plan."pg_data_proxy execution") 'private SPI executor'
    } else {
        assert (not ($plan | to json | str contains '"Foreign Scan"')) 'The legacy view still uses a foreign scan'
    }
}

# Save the legacy serving objects, and list the ones that a rollback restores. Return the archive and the list.
def save-legacy-objects [server: record, output: path]: nothing -> record {
    let bin = $env.PLUGIN_POSTGRES_BIN
    let archive = $output | path join serving.dump
    let restore_list = $output | path join restore.list

    checked 'Saving the legacy serving objects' ($bin | path join pg_dump) --dbname $server.url --schema-only --schema api --format custom --file $archive | ignore

    checked 'Listing the saved objects' ($bin | path join pg_restore) --list $archive
    | lines
    | where $it =~ '(^;|\brows(_fn)?\b)'
    | append ''
    | str join (char nl)
    | write-text $restore_list --force

    {archive: $archive, restore_list: $restore_list}
}

# Require both servers to serve the same objects, rows and grants as the baseline, in the given relation kind.
def assert-both-serve [
    primary: record
    standby: record
    kind: string
    baseline: record
]: nothing -> nothing {
    for server in [$primary $standby] { assert-serving $server $kind $baseline }
}

# Require the extension version before the cutover, and no extension after the rollback.
def assert-extension [servers: list<record>, query: string, expected: string]: nothing -> nothing {
    for server in $servers { assert equal (sql-result $server.url $query) $expected }
}

# Restart in both orders, and read the standby while the primary is offline.
def assert-restart-orders [primary: record, standby: record, baseline: record]: nothing -> nothing {
    start-server $standby --restart
    wait-replay $primary $standby

    stop-server $primary | ignore

    assert-serving $standby f $baseline

    start-server $primary
    start-server $primary --restart
    start-server $standby --restart
    wait-replay $primary $standby

    assert-both-serve $primary $standby f $baseline
}

# Require a dependent view to block the whole rollback transaction (2BP01), and leave no earlier DROP behind.
def assert-rollback-blocked [primary: record, rollback: string]: nothing -> nothing {
    'CREATE VIEW api.dependent AS SELECT * FROM api.rows;' | run-sql $primary.url

    let blocked = $rollback | psql-run $primary.url --set=VERBOSITY=sqlstate --set=schemas={api}

    assert equal $blocked.exit_code 3 'The rollback must refuse a dependent view'
    assert ($blocked.stderr | str contains 2BP01) 'The rollback failed for another reason'
    assert equal (sql-result $primary.url "SELECT to_regclass('api.alpha') IS NOT NULL") t 'An earlier DROP escaped the failed transaction'

    'DROP VIEW api.dependent;' | run-sql $primary.url
}

# Run the rollback script on the primary.
def run-rollback [primary: record, rollback: string, what: string]: nothing -> nothing {
    $rollback | psql-run $primary.url --set=schemas={api} | check-result $what | ignore
}

# Roll back, restore the legacy objects, and repeat the rollback: the repeat must change nothing.
def assert-rollback [
    primary: record
    rollback: string
    saved: record
    down: string
]: nothing -> nothing {
    run-rollback $primary $rollback 'Dropping the foreign tables'

    assert equal (
        sql-result $primary.url "SELECT to_regclass('api.rows') IS NULL AND to_regclass('api.alpha') IS NULL"
    ) t
    assert equal (
        sql-result $primary.url "SELECT to_regclass('api.unrelated') IS NOT NULL AND to_regclass('rollout_other_scope.kept') IS NOT NULL"
    ) t

    checked 'Restoring the legacy serving objects' ($env.PLUGIN_POSTGRES_BIN | path join pg_restore) --dbname $primary.url --exit-on-error --use-list $saved.restore_list $saved.archive | ignore

    'DROP FOREIGN TABLE rollout_other_scope.kept; DROP SCHEMA rollout_other_scope; DROP SERVER rollout_plugin;' | run-sql $primary.url
    $down | run-sql $primary.url

    run-rollback $primary $rollback 'Repeating the rollback'
}

# Build the disposable fixture and keep it for inspection.
def "main prepare" []: nothing -> nothing {
    prepare | ignore
}

# Run pg_regress: the core stage, then the application stage. Drop the databases at the end.
def "main regress" []: nothing -> nothing {
    cleanup

    let result = try {
        let output = prepare

        with-env {PLUGIN_FIXTURES: $output, PGPASSWORD: test} {
            let core = pg-regress $CORE_DATABASE runtime_schedule ($output | path join results core) --load-extension=pg_duckdb

            if $core.exit_code != 0 {
                $core
            } else {
                pg-regress $DATABASE application_schedule ($output | path join results application) --use-existing
                | update stdout {|out| $core.stdout + $out.stdout }
            }
        }
    } finally {
        cleanup
    }

    print --no-newline $result.stdout

    if $result.exit_code != 0 {
        print --stderr --no-newline $result.stderr
        exit $result.exit_code
    }
}

# Cancel a long DuckDB scan, and require the backend and the server to stay usable within a deadline.
def "main cancel" []: nothing -> nothing {
    let port = $env.TEST_POSTGRES_PORT
    let admin = test-url postgres $port
    let url = test-url $CANCEL_DATABASE $port
    let fixture = regress-path cancel setup.sql

    with-env {PGPASSWORD: test} {
        drop-databases $CANCEL_DATABASE
        $"CREATE DATABASE ($CANCEL_DATABASE);" | run-sql $admin

        try {
            $'CREATE EXTENSION pg_duckdb; ALTER DATABASE ($CANCEL_DATABASE) SET duckdb.unsafe_allow_execution_inside_functions = on;' | run-sql $url
            read-text $fixture | run-sql $url
            assert-usable $url

            let cancelled = cancel-case $url $admin

            # Inside DuckDB, pg_duckdb reports the cancel as XX000 with `Query cancelled`. Before DuckDB starts, PostgreSQL reports 57014.
            assert ($cancelled.result.stderr =~ '(canceling statement due to user request|Query cancelled)') $'The cancelled scan reported: ($cancelled.result.stderr)'
            assert-usable $url
            print $'ok - pg_cancel_backend ended the DuckDB scan in ($cancelled.seconds) and the server stays usable'

            let timed = timeout-case $url
            assert ($timed.result.stderr =~ '(canceling statement due to statement timeout|Query cancelled)') $'The timed scan reported: ($timed.result.stderr)'
            assert-usable $url
            print $'ok - statement_timeout ended the DuckDB scan in ($timed.seconds) and the server stays usable'
        } finally {
            # A scan that ignored the cancel still holds the database. Cancel it again, and wait, so the drop reports no second error.
            sql-result $admin (active-sessions 'pg_cancel_backend(pid)') | ignore
            poll {|| (sql-result $admin (active-sessions pid)) == '' } {interval: 200ms, max_attempts: 50} | ignore
            drop-databases $CANCEL_DATABASE
        }
    }
}

# Test the plugin, PostgreSQL and PostgREST together with Hurl and local SQL fixtures.
def "main http" []: nothing -> nothing {
    let tests = $env.DEVENV_ROOT | path join plugin tests postgrest
    let output = mktemp --directory --tmpdir-path $env.DEVENV_STATE plugin-http.XXXXXX
    let server = new-server $output postgres
    let http_port = port

    init-server $server
    start-server $server

    let result = try {
        read-text ($tests | path join setup.sql) | run-sql $server.url

        let postgrest = job spawn {
            with-env {
                PGRST_DB_URI: $server.url
                PGRST_SERVER_HOST: 127.0.0.1
                PGRST_SERVER_PORT: ($http_port | into string)
                PGRST_DB_SCHEMAS: api
                PGRST_DB_ANON_ROLE: plugin_http
                PGRST_DB_POOL: '1'
                PGRST_DB_PREPARED_STATEMENTS: 'false'
                PGRST_DB_MAX_ROWS: '1000'
                PGRST_DB_AGGREGATES_ENABLED: 'true'
                PGRST_DB_PLAN_ENABLED: 'true'
                PGRST_JWT_SECRET: plugin-http-test-secret-32-bytes!!
            } {
                postgrest out+err> ($output | path join postgrest.log)
            }
        }

        let ready = poll {|| try { http get $'http://127.0.0.1:($http_port)/' | ignore; true } catch { false } } {interval: 100ms, max_attempts: 200}

        if not $ready { fail $'PostgREST did not become ready. See ($output)' }

        let hurl = hurl --test --max-time 30 --variable $'host=127.0.0.1:($http_port)' ...(glob ($tests | path join '*.hurl') | sort) | complete

        job kill $postgrest

        $hurl
    } finally {
        if (stop-server $server).exit_code == 0 { rm --recursive --force $server.data }
    }

    print --no-newline $result.stdout
    print --stderr --no-newline $result.stderr

    check-log $server.log

    if $result.exit_code != 0 { fail $'HTTP tests failed. Logs: ($output)' }
}

# Rehearse the SQL cutover and rollback on a primary and a streaming standby.
def "main rollout" []: nothing -> nothing {
    # Ignore ambient libpq endpoints and credentials in this disposable stack.
    $env.PGHOSTADDR = '127.0.0.1'
    hide-env --ignore-errors PGSERVICE
    load-env {PGPASSFILE: /dev/null, PGPASSWORD: ''}

    let tests = regress-path rollout
    let output = mktemp --directory --tmpdir-path $env.DEVENV_STATE plugin-rollout.XXXXXX
    let primary = new-server $output primary
    let standby = new-server $output standby
    let migration = read-text ($env.DEVENV_ROOT | path join migrations console 00038_pg_data_proxy.sql) | split row '-- +goose Down'
    let up = $migration | first
    let down = $migration | last

    try {
        init-server $primary
        start-server $primary

        read-text ($tests | path join setup.sql) | run-sql $primary.url

        let saved = save-legacy-objects $primary $output
        let baseline = sql-json $primary.url 'SELECT plugin_rollout.snapshot()'

        checked 'Creating the standby backup' ($env.PLUGIN_POSTGRES_BIN | path join pg_basebackup) --dbname $primary.url --pgdata $standby.data --write-recovery-conf --wal-method stream --checkpoint fast --no-password | ignore

        start-server $standby
        wait-replay $primary $standby

        assert equal (sql-result $standby.url 'SELECT pg_is_in_recovery()') t

        assert-both-serve $primary $standby v $baseline
        (assert-extension
            [$primary $standby]
            "SELECT default_version FROM pg_available_extensions WHERE name='pg_data_proxy'"
            1.0.0
        )

        # Cutover: install the extension, then replace the view with a foreign table.
        $up | run-sql $primary.url
        read-text ($tests | path join cutover.sql) | run-sql $primary.url
        wait-replay $primary $standby

        assert-both-serve $primary $standby f $baseline
        assert-restart-orders $primary $standby $baseline

        let rollback = read-text ($tests | path join drop-foreign-tables.sql)

        assert-rollback-blocked $primary $rollback
        assert-rollback $primary $rollback $saved $down
        wait-replay $primary $standby

        start-server $standby --restart
        start-server $primary --restart
        wait-replay $primary $standby

        assert-both-serve $primary $standby v $baseline
        (assert-extension
            [$primary $standby]
            "SELECT count(*) FROM pg_extension WHERE extname='pg_data_proxy'"
            '0'
        )
    } catch {|err|
        print --stderr $'Rehearsal logs and archive: ($output)'

        $err.raw
    } finally {
        for server in [$standby $primary] {
            if ($server.data | path join postmaster.pid | path exists) {
                stop-server $server | ignore
            }
        }

        rm --recursive --force $primary.data $standby.data
    }

    check-log $primary.log
    check-log $standby.log

    print $'Primary and standby rollout and rollback passed. Logs: ($output)'
}

# Show the plugin check commands.
def main []: nothing -> nothing {
    help main
}
