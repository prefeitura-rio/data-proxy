use std/assert
use lib.nu [
    check-result
    checked
    dbos-migrate
    fail
    goose-up
    read-text
    poll
    render-template
    run-sql
    test-url
    write-text
]

const DATABASE = 'pg_data_proxy_regress'
const CATALOG = 'pg_data_proxy_catalog'
const CORE_DATABASE = 'pg_data_proxy_core'
const SCHEMA = 'default__plugin'

# Render imports from the production template root with native minijinja.
def render [template: path, context: record = {}]: nothing -> string {
    try {
        let text = read-text $template
        | str replace --all '"postgres/' $'"($env.PLUGIN_TEMPLATES)/postgres/'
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

# Quote fixture values through the same SQL literal macro as production.
def literal [value: string]: nothing -> string {
    render ($env.DEVENV_ROOT | path join plugin tests regress fixtures literal.sql) {value: $value}
    | str trim
}

# Remove only the three fixed databases that this component owns.
def cleanup []: nothing -> nothing {
    'DROP DATABASE IF EXISTS pg_data_proxy_core WITH (FORCE); DROP DATABASE IF EXISTS pg_data_proxy_regress WITH (FORCE); DROP DATABASE IF EXISTS pg_data_proxy_catalog WITH (FORCE);'
    | run-sql (test-url postgres $env.TEST_POSTGRES_PORT)
}

# Prepare production migrations, RBAC, S3 snapshots and typed scan callbacks.
def prepare []: nothing -> record {
    try {
        let root = $env.DEVENV_ROOT
        let port = $env.TEST_POSTGRES_PORT
        let url = test-url $DATABASE $port
        let catalog = test-url $CATALOG $port
        let templates = $root | path join sync src sync templates
        let fixtures = $root | path join plugin tests regress fixtures
        let output = $env.DEVENV_STATE | path join plugin fixtures
        mkdir $output ($output | path join results)
        $env.PLUGIN_TEMPLATES = $output | path join templates
        mkdir ($env.PLUGIN_TEMPLATES | path join postgres views)

        # Normalize root imports for minijinja's file-relative loader.

        for name in [postgres/macros.sql postgres/views/macros.sql] {
            read-text ($templates | path join $name)
            | str replace --all '"postgres/' $'"($env.PLUGIN_TEMPLATES)/postgres/'
            | save --force ($env.PLUGIN_TEMPLATES | path join $name)
        }

        cleanup
        'CREATE DATABASE pg_data_proxy_regress; CREATE DATABASE pg_data_proxy_catalog;' | run-sql (test-url postgres $port)
        'CREATE EXTENSION pg_duckdb; ALTER DATABASE pg_data_proxy_regress SET duckdb.unsafe_allow_execution_inside_functions = on; ALTER DATABASE pg_data_proxy_regress SET duckdb.unsafe_allow_mixed_transactions = on;' | run-sql $url

        let rules_text = read-text ($root | path join chart files config rbac.toml)
        let rules = $rules_text | from toml
        let roles = $rules.roles
        | get name
        | prepend [user duckdb]
        | each {|name| literal $name }
        | str join ', '

        render-template ($root | path join chart files templates postgres create_roles.sql) {
            roles: $roles
            baseline_role: "'user'"
            anonymous_role: "'anon'"
            serving_role: "'serving'"
            serving_password: "'test'"
            signer_role: "'migration_signer'"
            signer_password: "'test'"
        } | run-sql $url
        dbos-migrate $url
        let migration_roles = {AUTH_USER_ROLE: user}
        goose-up console $url --to 37 --roles $migration_roles
        render ($fixtures | path join before_install.sql) | run-sql $url
        goose-up console $url --roles $migration_roles
        goose-up console $url --roles $migration_roles
        let migration = read-text ($root | path join migrations console 00038_pg_data_proxy.sql)
        | split row '-- +goose Down'
        $migration.0 | save --force ($output | path join install_up.sql)
        $migration.1 | save --force ($output | path join install_down.sql)
        render ($fixtures | path join apply_install.sql) {up: $migration.0} | run-sql $url
        goose-up ducklake $catalog
        render-template ($root | path join chart files templates postgres load_rbac.sql) {
            rules: $rules
            anonymous_role: '"anon"'
            source_hash: ($rules_text | hash sha256)
        } | run-sql $url
        render-template ($root | path join chart files templates postgres create_schema.sql) {
            schema: $SCHEMA
            user_role: '"user"'
        } | run-sql $url

        for name in [
            quoting
            snapshot
            coverage
            plan
            response
            filter
            scan
            scan_aggregate
            aggregate
            ranges
            generic
        ] {
            render ($templates | path join postgres views routing $'($name).sql') {schema: data_proxy} | run-sql $url
        }

        let storage = {
            endpoint: $env.TEST_S3_ENDPOINT
            access_key: $env.TEST_S3_ACCESS_KEY
            secret_key: $env.TEST_S3_SECRET_KEY
        }
        (
            curl --fail --silent --show-error
            --aws-sigv4 aws:amz:us-east-1:s3
            --user $'($storage.access_key):($storage.secret_key)'
            --request PUT $'http://($storage.endpoint)/test-bucket'
        )
        | complete
        | check-result 'Creating the plugin test bucket'
        | ignore
        let context = $storage | merge {
            schema: $SCHEMA
            catalog_url: $catalog
            port: $port
            catalog_database: $CATALOG
            data_path: 's3://test-bucket/plugin/'
            literal_probe: "a'b\\c"
        }
        render ($fixtures | path join setup.sql) $context | run-sql $url
        let columns = open ($fixtures | path join columns.json)
        let common = {
            schema: $SCHEMA
            schema_literal: (literal $SCHEMA)
            scope_path: "'default.plugin.rows'"
            app_schema: data_proxy
            function_name: read_plugin
            dl_function: rows_dl_fn
            duckdb_view: dl_default__plugin_rows
            columns: $columns
            filter_columns: (
                literal '{"id":"bigint","flag":"boolean","name":null,"amount":null,"payload":null,"stamp":null}'
            )
            claim_setting: "'app.claim_sub'"
            rls_mappings: (literal '[{"col":"id","ut":"id","ty":"BIGINT","grp":null}]')
            source_table: "'p.default__plugin.rows'"
            fallback_sources: []
            user_role: '"user"'
            source_expression: '"dl_default__plugin".rows'
            metadata_schema: $SCHEMA
            data_path: $context.data_path
        }
        render ($templates | path join postgres views ducklake.sql) ($common | merge {function_name: rows_dl_fn}) | run-sql $url
        render ($templates | path join postgres views ducklake.sql) ($common | merge {
            function_name: rows_partial_dl_fn
            source_expression: '"dl_default__plugin".rows_partial'
        }) | run-sql $url
        render ($templates | path join postgres create_snapshot.sql) ($common | merge {function_name: snapshot}) | run-sql $url
        render ($templates | path join postgres views create_executor.sql) $common | run-sql $url
        render ($templates | path join postgres views create_aggregate.sql) ($common | merge {function_name: agg_plugin}) | run-sql $url
        let merged = $common | merge {
            dl_function: rows_partial_dl_fn
            fallback_sources: [
                {name: fallback, function: rows_fallback, view: fallback_default__plugin_rows}
            ]
        }
        render ($templates | path join postgres views create_executor.sql) ($merged | merge {function_name: read_plugin_merged}) | run-sql $url
        render ($templates | path join postgres views create_aggregate.sql) ($merged | merge {function_name: agg_plugin_merged}) | run-sql $url
        let declarations = [
            'id bigint'
            'flag boolean'
            'name text'
            'amount numeric'
            'payload jsonb'
            'stamp timestamp'
        ]
        let foreign_tables = [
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
        ] | each {|table|
            render ($templates | path join postgres views create_foreign_table.sql) ($table | merge {
                schema: $SCHEMA
                declarations: $declarations
            })
        } | str join ';'
        $foreign_tables | save --force ($output | path join foreign_tables.sql)
        render ($fixtures | path join context.sql) $context | save --force ($output | path join context.sql)
        {url: $url, output: $output}
    } catch {|err|
        fail $'Cannot prepare the plugin fixture: ($err.msg)'
    }
}

# Prepare a disposable fixture for inspection without running assertions.
def 'main prepare' []: nothing -> nothing {
    prepare | ignore
}

# Keep synthetic extension lifecycle tests separate from the migrated application.
def regress [
    database: string
    schedule: string
    output: path
    --existing
]: nothing -> record {
    let options = if $existing { ['--use-existing'] } else { ['--load-extension=pg_duckdb'] }
    (
        ^$env.PG_REGRESS
        --host=127.0.0.1 $'--port=($env.TEST_POSTGRES_PORT)'
        --user=test $'--dbname=($database)' ...$options
        $'--inputdir=($env.DEVENV_ROOT)/plugin/tests/regress'
        $'--outputdir=($output)'
        $'--schedule=($env.DEVENV_ROOT)/plugin/tests/regress/($schedule)'
    ) | complete
}

# Run native pg_regress and preserve its exit status after database cleanup.
def 'main regress' []: nothing -> nothing {
    let fixture = try { prepare } catch {|err|
        cleanup
        fail $err.msg
    }
    let result = with-env {PLUGIN_FIXTURES: $fixture.output, PGPASSWORD: test} {
        let core = regress $CORE_DATABASE runtime_schedule ($fixture.output | path join results core)
        if $core.exit_code != 0 {
            $core
        } else {
            regress $DATABASE application_schedule ($fixture.output | path join results application) --existing
            | update stdout {|output| $core.stdout + $output.stdout }
        }
    }
    cleanup
    print --no-newline $result.stdout
    if $result.exit_code != 0 {
        print --stderr --no-newline $result.stderr
        exit $result.exit_code
    }
}

# Reject backend crashes without treating ordinary SQL errors as crashes.
def check-postgres-log [log: string]: nothing -> nothing {
    let crashes = $log | lines | where $it =~ '(?i)(server process .*terminated by signal|terminating any other active server processes|PANIC:|segmentation fault)'
    if ($crashes | is-not-empty) {
        fail $'PostgreSQL backend crash: ($crashes | str join (char nl))'
    }
}

# Test only the plugin/PostgreSQL/PostgREST boundary with local SQL fixtures.
def 'main http' []: nothing -> nothing {
    let tests = $env.DEVENV_ROOT | path join plugin tests postgrest
    let output = mktemp --directory --tmpdir-path $env.DEVENV_STATE plugin-http.XXXXXX
    let pgdata = $output | path join pgdata
    let postgres_log = $output | path join postgres.log
    let server_log = $output | path join postgrest.log
    let pg_port = port
    let url = $'postgresql://plugin_test@127.0.0.1:($pg_port)/postgres'
    ^($env.PLUGIN_POSTGRES_BIN | path join initdb) --pgdata $pgdata --username plugin_test --auth trust --encoding UTF8 --no-locale
    | complete
    | check-result 'Initializing the HTTP test database'
    | ignore
    ^($env.PLUGIN_POSTGRES_BIN | path join pg_ctl) --pgdata $pgdata --log $postgres_log --options $"-p ($pg_port) -h 127.0.0.1 -k ''" --wait start
    | complete
    | check-result 'Starting the HTTP test database'
    | ignore
    let http_port = port
    let result = try {
        read-text ($tests | path join setup.sql) | run-sql $url
        let server = job spawn {
            with-env {
                PGRST_DB_URI: $url
                PGRST_SERVER_HOST: 127.0.0.1
                PGRST_SERVER_PORT: ($http_port | into string)
                PGRST_DB_SCHEMAS: api
                PGRST_DB_ANON_ROLE: plugin_http
                PGRST_DB_POOL: '1'
                PGRST_DB_PREPARED_STATEMENTS: 'false'
                PGRST_DB_MAX_ROWS: '1000'
                PGRST_DB_AGGREGATES_ENABLED: 'true'
                PGRST_DB_PLAN_ENABLED: 'true'
            } {
                postgrest out+err> $server_log
            }
        }
        let response = try {
            let deadline = (date now) + 20sec
            loop {
                let ready = try {
                    http get $'http://127.0.0.1:($http_port)/' | ignore
                    true
                } catch {
                    false
                }
                if $ready { break }
                if (date now) > $deadline {
                    fail $'PostgREST did not become ready. See ($server_log)'
                }
                sleep 100ms
            }
            hurl --test --max-time 30 --variable $'host=127.0.0.1:($http_port)' ...((glob ($tests | path join '*.hurl')) | sort)
            | complete
        } catch {|err|
            {exit_code: 1, stdout: '', stderr: $err.msg}
        }
        if (job list | where id == $server | is-not-empty) { job kill $server }
        $response
    } catch {|err|
        {exit_code: 1, stdout: '', stderr: $err.msg}
    }
    let stopped = ^($env.PLUGIN_POSTGRES_BIN | path join pg_ctl) --pgdata $pgdata --mode fast --wait stop | complete
    if $stopped.exit_code == 0 {
        try { rm --recursive $pgdata } catch {|err| fail $'Cannot remove HTTP test cluster: ($err.msg)' }
    }
    print --no-newline $result.stdout
    print --stderr --no-newline $result.stderr
    check-postgres-log (read-text $postgres_log)
    if $result.exit_code != 0 { fail $'HTTP tests failed. Logs: ($output)' }
    $stopped | check-result 'Stopping the HTTP test database' | ignore
}

# Read one deterministic SQL probe without psql command tags or startup files.
def sql-result [url: string, sql: string]: nothing -> string {
    checked 'Executing rollout SQL probe' ($env.PLUGIN_POSTGRES_BIN | path join psql) --no-psqlrc --quiet --tuples-only --no-align --set=ON_ERROR_STOP=1 --dbname $url --command $sql
    | str trim
}

# Wait for a known WAL position, not an arbitrary replication delay.
def wait-replay [primary: string, standby: string]: nothing -> nothing {
    let lsn = sql-result $primary 'SELECT pg_current_wal_lsn()'
    let query = "SELECT coalesce(pg_last_wal_replay_lsn() >= '" + $lsn + "'::pg_lsn,false)"
    let ready = poll {||
        (sql-result $standby $query) == t
    } {interval: 100ms, max_attempts: 200}
    assert $ready $'Standby did not replay WAL through ($lsn)'
}

# Require the same application rows, serving grants, owner and execution path.
def assert-serving [url: string, kind: string, baseline: record]: nothing -> nothing {
    try {
        assert equal (
            sql-result $url "SELECT relkind FROM pg_class WHERE oid='api.rows'::regclass"
        ) $kind
        let actual = sql-result $url 'SELECT plugin_rollout.snapshot()' | from json
        assert equal $actual $baseline 'serving rows, application data, owner or grants changed'
        for role in [rollout_request rollout_auditor] {
            let query = $'SET ROLE ($role); ' + 'SELECT jsonb_agg(to_jsonb(r) ORDER BY id) FROM api.rows r'
            let rows = sql-result $url $query | from json
            assert equal $rows $baseline.rows $'($role) cannot read the expected rows'
        }
        let plan = sql-result $url 'EXPLAIN (FORMAT JSON) SELECT * FROM api.rows'
        if $kind == f {
            let root = $plan | from json | first | get Plan
            assert equal $root."pg_data_proxy execution" 'private SPI executor'
        } else {
            assert (not ($plan | str contains '"Foreign Scan"')) 'rollback still uses a foreign scan'
        }
    } catch {|err|
        error make {msg: $'Serving probe failed on ($url), expected relation kind ($kind)'}
        $err.raw
    }
}

# Rehearse SQL cutover and rollback on disposable primary and streaming standby servers.
def 'main rollout' []: nothing -> nothing {
    # Ignore ambient libpq endpoints and credentials in this disposable stack.
    $env.PGHOSTADDR = '127.0.0.1'
    hide-env --ignore-errors PGSERVICE
    load-env { PGPASSFILE: /dev/null, PGPASSWORD: '' }
    let tests = $env.DEVENV_ROOT | path join plugin tests regress rollout
    let output = mktemp --directory --tmpdir-path $env.DEVENV_STATE plugin-rollout.XXXXXX
    let primary = $output | path join primary
    let standby = $output | path join standby
    let primary_log = $output | path join primary.log
    let standby_log = $output | path join standby.log
    let primary_port = port | into string
    let primary_url = $'postgresql://plugin_test@127.0.0.1:($primary_port)/postgres'
    let bin = $env.PLUGIN_POSTGRES_BIN
    try {
        checked 'Initializing rehearsal primary' ($bin | path join initdb) --pgdata $primary --username plugin_test --auth trust --encoding UTF8 --no-locale | ignore
        checked 'Starting rehearsal primary' ($bin | path join pg_ctl) --pgdata $primary --log $primary_log --options $"-p ($primary_port) -h 127.0.0.1 -k ''" --wait start | ignore
        read-text ($tests | path join setup.sql) | run-sql $primary_url
        let baseline = sql-result $primary_url 'SELECT plugin_rollout.snapshot()' | from json
        let legacy_function = sql-result $primary_url "SELECT pg_get_functiondef('api.rows_fn()'::regprocedure)"
        let archive = $output | path join serving.dump
        checked 'Saving legacy serving definitions and grants' ($bin | path join pg_dump) --dbname $primary_url --schema-only --schema api --format custom --file $archive | ignore
        let archive_list = checked 'Listing saved serving objects' ($bin | path join pg_restore) --list $archive
        $archive_list | save --force ($output | path join archive.list)
        let restore_list = $output | path join restore.list
        $archive_list | lines | where $it =~ '(^;|\brows(_fn)?\b)' | append '' | str join (char nl) | save --force $restore_list
        checked 'Creating streaming standby backup' ($bin | path join pg_basebackup) --dbname $primary_url --pgdata $standby --write-recovery-conf --wal-method stream --checkpoint fast --no-password | ignore
        let standby_port = port | into string
        let standby_url = $'postgresql://plugin_test@127.0.0.1:($standby_port)/postgres'
        checked 'Starting rehearsal standby' ($bin | path join pg_ctl) --pgdata $standby --log $standby_log --options $"-p ($standby_port) -h 127.0.0.1 -k ''" --wait start | ignore
        wait-replay $primary_url $standby_url
        assert equal (sql-result $primary_url 'SELECT pg_is_in_recovery()') f
        assert equal (sql-result $standby_url 'SELECT pg_is_in_recovery()') t
        for url in [$primary_url $standby_url] {
            assert-serving $url v $baseline
            assert equal (
                sql-result $url "SELECT default_version FROM pg_available_extensions WHERE name='pg_data_proxy'"
            ) 1.0.0
            "LOAD '$libdir/pg_data_proxy';" | run-sql $url
        }
        let migration = read-text ($env.DEVENV_ROOT | path join migrations console 00038_pg_data_proxy.sql) | split row '-- +goose Down'
        $migration | first | run-sql $primary_url
        read-text ($tests | path join cutover.sql) | run-sql $primary_url
        wait-replay $primary_url $standby_url
        for url in [$primary_url $standby_url] {
            assert-serving $url f $baseline
            assert equal (
                sql-result $url "SELECT extversion FROM pg_extension WHERE extname='pg_data_proxy'"
            ) 1.0.0
        }

        # Exercise the real legacy view template and the extension's dependency guard.
        $legacy_function | run-sql $primary_url
        let legacy_view = render-template (
            $env.DEVENV_ROOT
            | path join sync src sync templates postgres views create_view.sql
        ) {
            schema: api, view_name: rows, function_name: rows_fn, columns: [id 'payload::jsonb AS payload']
        }
        for case in [
            {sql: $legacy_view, state: '42809'}
            {sql: 'DROP VIEW IF EXISTS api.rows', state: '42809'}
            {sql: 'DROP EXTENSION pg_data_proxy', state: 2BP01}
        ] {
            let result = $case.sql | ^($bin | path join psql) --dbname $primary_url --no-psqlrc --quiet --set=ON_ERROR_STOP=1 --set=VERBOSITY=sqlstate | complete
            assert equal $result.exit_code 3 'unsafe legacy DDL did not fail'
            assert ($result.stderr | str contains $case.state) 'unexpected legacy DDL SQLSTATE'
            $result.stderr | save --append ($output | path join expected-errors.log)
        }
        'DROP FUNCTION api.rows_fn();' | run-sql $primary_url

        # Restart readers first, and read the standby while the primary is offline.
        checked 'Restarting standby before primary' ($bin | path join pg_ctl) --pgdata $standby --log $standby_log --mode fast --wait restart | ignore
        wait-replay $primary_url $standby_url
        assert-serving $standby_url f $baseline
        checked 'Stopping primary while standby serves' ($bin | path join pg_ctl) --pgdata $primary --mode fast --wait stop | ignore
        assert-serving $standby_url f $baseline
        checked 'Starting primary after standby' ($bin | path join pg_ctl) --pgdata $primary --log $primary_log --options $"-p ($primary_port) -h 127.0.0.1 -k ''" --wait start | ignore
        wait-replay $primary_url $standby_url
        # Also exercise primary-first restarts without losing replicated definitions.
        checked 'Restarting primary before standby' ($bin | path join pg_ctl) --pgdata $primary --log $primary_log --mode fast --wait restart | ignore
        checked 'Restarting standby after primary' ($bin | path join pg_ctl) --pgdata $standby --log $standby_log --mode fast --wait restart | ignore
        wait-replay $primary_url $standby_url
        assert-serving $primary_url f $baseline
        assert-serving $standby_url f $baseline

        # A dependency must reject the whole selected-schema rollback transaction.
        'CREATE VIEW api.dependent AS SELECT * FROM api.rows;' | run-sql $primary_url
        let rollback = read-text ($tests | path join drop-foreign-tables.sql)
        let blocked = $rollback | ^($bin | path join psql) --dbname $primary_url --no-psqlrc --quiet --set=ON_ERROR_STOP=1 --set=VERBOSITY=sqlstate --set=schemas={api} | complete
        assert equal $blocked.exit_code 3 'rollback must refuse a dependent view'
        assert ($blocked.stderr | str contains 2BP01) 'rollback failed for an unexpected reason'
        $blocked.stderr | save --append ($output | path join expected-errors.log)
        assert equal (sql-result $primary_url "SELECT to_regclass('api.alpha') IS NOT NULL") t 'an earlier DROP escaped the failed transaction'
        assert-serving $primary_url f $baseline
        'DROP VIEW api.dependent;' | run-sql $primary_url
        $rollback | ^($bin | path join psql) --dbname $primary_url --no-psqlrc --quiet --set=ON_ERROR_STOP=1 --set=schemas={api} | complete | check-result 'Dropping selected foreign tables' | ignore
        assert equal (
            sql-result $primary_url "SELECT to_regclass('api.rows') IS NULL AND to_regclass('api.alpha') IS NULL"
        ) t
        assert equal (
            sql-result $primary_url "SELECT to_regclass('api.unrelated') IS NOT NULL AND to_regclass('rollout_other_scope.kept') IS NOT NULL"
        ) t
        checked 'Restoring legacy definitions and grants' ($bin | path join pg_restore) --dbname $primary_url --exit-on-error --use-list $restore_list $archive | ignore
        'DROP FOREIGN TABLE rollout_other_scope.kept; DROP SCHEMA rollout_other_scope; DROP SERVER rollout_plugin;' | run-sql $primary_url
        $migration | last | run-sql $primary_url
        # Repeating the drop must leave restored views and unrelated objects alone.
        $rollback | ^($bin | path join psql) --dbname $primary_url --no-psqlrc --quiet --set=ON_ERROR_STOP=1 --set=schemas={api} | complete | check-result 'Repeating selected-table rollback' | ignore
        wait-replay $primary_url $standby_url
        checked 'Restarting restored standby views' ($bin | path join pg_ctl) --pgdata $standby --log $standby_log --mode fast --wait restart | ignore
        checked 'Restarting restored primary views' ($bin | path join pg_ctl) --pgdata $primary --log $primary_log --mode fast --wait restart | ignore
        wait-replay $primary_url $standby_url
        for url in [$primary_url $standby_url] {
            assert-serving $url v $baseline
            assert equal (
                sql-result $url "SELECT count(*) FROM pg_extension WHERE extname='pg_data_proxy'"
            ) '0'
            assert equal (sql-result $url "SELECT to_regclass('api.unrelated') IS NOT NULL") t
        }
    } catch {|err|
        print --stderr $'Rehearsal logs and archive: ($output)'
        $err.raw
    } finally {
        let failures = [$standby $primary] | each {|data|
            if ($data | path join postmaster.pid | path exists) {
                let stopped = ^($bin | path join pg_ctl) --pgdata $data --mode fast --wait stop | complete
                if $stopped.exit_code != 0 { $stopped.stderr }
            }
        } | compact
        assert ($failures | is-empty) $'Rehearsal shutdown failed: ($failures | str join (char nl))'
        rm --recursive --force $primary $standby
    }
    check-postgres-log (read-text $primary_log)
    check-postgres-log (read-text $standby_log)
    {
        postgres: (
            checked 'Reading rehearsal PostgreSQL version' ($bin | path join postgres) --version
            | str trim
        )
        scope: 'native SQL lifecycle only'
        relation_path: 'view -> foreign table -> view'
        restarts: [
            'standby first'
            'primary first'
            'standby reads while primary is offline'
        ]
        data_and_grants_preserved: true
        cnpg_verified: false
        parquet_verified: false
        old_image_verified: false
        failover_verified: false
    } | to json | write-text ($output | path join report.json) --force
    print $'Native SQL primary/standby rollout and rollback passed. Logs: ($output)'
}

# Bound every observer and client command independently of PostgreSQL interrupts.
def repro-sql [
    container: string
    sql: string
    --seconds: int = 3
    --application: string = plugin_repro_observer
]: nothing -> record {
    $sql | (
        timeout --signal=TERM $'($seconds)s' podman exec --interactive
            --env PGCONNECT_TIMEOUT=1 --env PGOPTIONS='-c statement_timeout=2000 -c lock_timeout=1000'
            --env $'PGAPPNAME=($application)' $container
            psql --no-psqlrc --quiet --tuples-only --no-align --username plugin_repro --dbname postgres
            --set=ON_ERROR_STOP=1 --set=VERBOSITY=verbose
    ) | complete
}

# Observe only the diagnostic session, never another test or application backend.
def repro-activity [container: string, application: string]: nothing -> list<any> {
    let sql = "SELECT coalesce(jsonb_agg(jsonb_build_object('pid',pid,'state',state,'wait_event_type',wait_event_type,'wait_event',wait_event,'query',query)), '[]') FROM pg_stat_activity WHERE application_name = '" + $application + "'"
    let observed = repro-sql $container $sql | check-result 'Observing the diagnostic backend'
    try {
        $observed | from json
    } catch {|err|
        fail $'Cannot parse the diagnostic backend list: ($err.msg)'
    }
}

# Preserve wait-event samples while the parent enforces its own deadline.
def repro-wait [
    container: string
    application: string
    done: path
    budget: duration
]: nothing -> record {
    let start = date now
    mut samples = []
    while (not ($done | path exists)) and ((date now) - $start < $budget) {
        $samples ++= [
            {
                elapsed_ms: (((date now) - $start) / 1ms)
                activity: (repro-activity $container $application)
            }
        ]
        sleep 100ms
    }
    {
        finished: ($done | path exists)
        samples: $samples
    }
}

# Reproduce B02 outside the gate, without SIGKILL or changes to serving sessions.
def 'main reproduce-forced' []: nothing -> nothing {
    let output = mktemp --directory --tmpdir-path /tmp/pi plugin-forced.XXXXXX
    let container = $'plugin-forced-(random uuid)'
    # Use the content-tagged test image, but never run the forced query in the shared service.
    let image = $env.TEST_POSTGRES_IMAGE
    checked 'Checking the plugin test image' podman image exists $image | ignore
    (
        checked 'Starting the disposable diagnostic server' podman run --detach --name $container
            --tmpfs /var/lib/postgresql:rw,size=512m
            --env POSTGRES_USER=plugin_repro --env POSTGRES_PASSWORD=plugin-repro-only
            $image postgres -c shared_preload_libraries=pg_duckdb
            -c duckdb.unsafe_allow_execution_inside_functions=on
    ) | ignore
    let report = try {
        # The image starts a socket-only init server first. Wait for the final TCP server.
        let ready = poll {||
            (podman exec $container pg_isready --host 127.0.0.1 --username plugin_repro | complete).exit_code == 0
        } {interval: 200ms, max_attempts: 100}
        assert $ready 'The diagnostic server did not start'
        let fixture = r#'
CREATE EXTENSION pg_duckdb;
CREATE EXTENSION pg_data_proxy;
CREATE FUNCTION data_proxy.repro_read(jsonb) RETURNS TABLE(id bigint, flag boolean)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog, data_proxy, pg_temp AS $$
BEGIN
    IF current_setting('plugin_repro.slow',true) = 'on' THEN
        PERFORM pg_sleep(30);
    END IF;
    RETURN QUERY SELECT (r['id'])::bigint, (r['flag'])::boolean
    FROM duckdb.query('SELECT i::BIGINT id, i%2=0 flag FROM range(10) t(i)') r;
END $$;
CREATE SERVER repro_server FOREIGN DATA WRAPPER pg_data_proxy;
CREATE FOREIGN TABLE public.repro_rows(id bigint, flag boolean) SERVER repro_server
OPTIONS(read_function 'data_proxy.repro_read');
'#
        repro-sql $container $fixture --seconds 10 | check-result 'Preparing the diagnostic fixture' | ignore
        let query = 'SELECT flag, count(*) AS n FROM public.repro_rows GROUP BY flag'
        let control_start = date now
        let control = repro-sql $container (
            "SET duckdb.force_execution=off; SELECT jsonb_agg(r ORDER BY flag) FROM (" + $query + ") r"
        ) --seconds 5
        let control_ms = ((date now) - $control_start) / 1ms
        let rows = $control | check-result 'Running the non-forced control' | from json
        assert equal $rows [
            {flag: false, n: 5}
            {flag: true, n: 5}
        ]

        let cancel_done = $output | path join cancel.json
        let cancel_sql = r#'
SET duckdb.force_execution=off;
SET statement_timeout='10s';
SET plugin_repro.slow=on;
\set ON_ERROR_STOP off
SELECT * FROM public.repro_rows;
\echo CANCEL_SQLSTATE :SQLSTATE
SET plugin_repro.slow=off;
SELECT 'backend usable';
'#
        job spawn {
            repro-sql $container $cancel_sql --seconds 15 --application plugin_repro_cancel
            | to json | write-text $cancel_done
        } | ignore
        let sleeping = poll {||
            repro-activity $container plugin_repro_cancel | any {|r| $r.wait_event == PgSleep }
        } {interval: 50ms, max_attempts: 50}
        assert $sleeping 'The slow FDW control did not reach pg_sleep'
        let cancel_start = date now
        repro-sql $container "SELECT pg_cancel_backend(pid) FROM pg_stat_activity WHERE application_name='plugin_repro_cancel'"
        | check-result 'Cancelling the ordinary FDW scan'
        | ignore
        let cancelled = repro-wait $container plugin_repro_cancel $cancel_done 2sec
        assert $cancelled.finished 'The ordinary FDW scan did not cancel within two seconds'
        let cancel_ms = ((date now) - $cancel_start) / 1ms
        let baseline = open $cancel_done
        assert equal $baseline.exit_code 0 $baseline.stderr
        assert ($baseline.stdout | str contains 'CANCEL_SQLSTATE 57014') 'Missing SQLSTATE 57014'
        assert ($baseline.stdout | str contains 'backend usable') 'Cancellation did not leave a usable backend'

        let plan = repro-sql $container $'SET duckdb.force_execution=on; EXPLAIN ($query)' --seconds 6
        # EXPLAIN itself can fail. Preserve that evidence without assuming a cause.
        $plan | to json | write-text ($output | path join explain.json)
        let done = $output | path join forced.json
        let start = date now
        job spawn {
            repro-sql $container $"SET statement_timeout='5s'; SET duckdb.force_execution=on; ($query);" --seconds 23 --application plugin_repro_forced
            | to json | write-text $done
        } | ignore
        mut observed = repro-wait $container plugin_repro_forced $done 12sec
        mut samples = $observed.samples
        mut outcome = if $observed.finished {
            if (open $done).exit_code == 0 { 'completed' } else { 'rejected' }
        } else { 'stuck' }
        mut signals = []
        for stage in [
            {function: pg_cancel_backend, outcome: cancelled}
            {function: pg_terminate_backend, outcome: terminated}
        ] {
            if $observed.finished { break }
            let signal = repro-sql $container (
                "SELECT " + $stage.function + "(pid) FROM pg_stat_activity WHERE application_name='plugin_repro_forced'"
            )
            $signals ++= [
                {
                    signal: $stage.function
                    elapsed_ms: (((date now) - $start) / 1ms)
                    result: $signal
                }
            ]
            $observed = repro-wait $container plugin_repro_forced $done 3sec
            $samples ++= $observed.samples
            if $observed.finished { $outcome = $stage.outcome }
        }
        let activity = repro-activity $container plugin_repro_forced
        if ($activity | is-not-empty) { $outcome = 'stuck' }
        {
            outcome: $outcome
            elapsed_ms: (((date now) - $start) / 1ms)
            cancel_freed: ($outcome == cancelled)
            backend_freed: ($activity | is-empty)
            control: {outcome: completed, elapsed_ms: $control_ms, rows: $rows}
            cancel_control: {sqlstate: '57014', elapsed_ms: $cancel_ms, backend_usable: true}
            explain: $plan
            signals: $signals
            samples: $samples
            client: (if ($done | path exists) { open $done } else { null })
            container: $container
        }
    } catch {|err|
        {outcome: harness-error, error: $err.rendered, container: $container}
    }
    # SIGQUIT is PostgreSQL immediate shutdown, not successful cancellation.
    # Never use podman stop's SIGKILL fallback, even for this disposable server.
    let shutdown = if $report.outcome in [completed rejected cancelled] { 'INT' } else { 'QUIT' }
    podman kill --signal $shutdown $container | complete | ignore
    let stopped = poll {||
            let state = podman inspect --format '{{.State.Running}}' $container | complete
            $state.exit_code == 0 and ($state.stdout | str trim) == 'false'
        } {interval: 100ms, max_attempts: 30}
    let log = podman logs $container | complete
    let tail = if $log.exit_code == 0 {
        ($log.stdout + $log.stderr) | lines | last 100 | str join (char nl)
    } else {
        $'Cannot read container logs: ($log.stderr | str trim)'
    }
    $tail | write-text ($output | path join postgres.log)
    let report = $report | merge {cleanup_stopped: $stopped, cleanup_signal: $shutdown, log_tail: $tail}
    $report | to json | write-text ($output | path join result.json)
    if $stopped {
        podman rm --volumes $container | complete | check-result 'Removing the diagnostic container' | ignore
    }
    print $'Diagnostic report: ($output)/result.json'
    print (
        $report
        | select --optional outcome elapsed_ms cancel_freed backend_freed cleanup_stopped
    )
    assert $report.cleanup_stopped $'Immediate shutdown failed. Retain container ($container) for inspection. No SIGKILL follows.'
    if $report.outcome == harness-error { fail $'The diagnostic harness failed: ($report.error)' }
    if $report.outcome == stuck { fail 'B02 remains stuck after cancellation and termination. See result.json.' }
    # The FDW must reject forced execution promptly, with its own message and no signal.
    let rejected = $report.outcome == rejected and $report.elapsed_ms < 5000 and (
        $report.client.stderr
        | str contains 'duckdb.force_execution is not supported on pg_data_proxy foreign tables'
    )
    if not $rejected { fail $'Forced execution must fail promptly with the FDW message. Outcome: ($report.outcome). See result.json.' }
}

# Run a bounded SQL file in the disposable profile server and return its output.
def profile-sql [
    container: string
    file: path
    samples: int
    warmups: int
    database: string = postgres
]: nothing -> string {
    read-text $file
    | (
        timeout --signal=TERM 600s podman exec --interactive --env PGCONNECT_TIMEOUT=2 $container
            psql --no-psqlrc --set=ON_ERROR_STOP=1 $'--set=samples=($samples)' $'--set=warmups=($warmups)'
            --username plugin_profile --dbname $database
    )
    | complete
    | check-result 'Running the scan profile'
}

# Profile equivalent scan paths outside the gate. Each case runs in one backend.
def 'main profile-scan' [
    --samples: int = 20 # Timed iterations of each case after the warmups
    --warmups: int = 3 # Discarded iterations that load the engine and caches
]: nothing -> nothing {
    assert ($samples >= 20) 'B03 requires at least 20 samples per case'
    let output = mktemp --directory --tmpdir-path /tmp/pi plugin-profile.XXXXXX
    let container = $'plugin-profile-(random uuid)'
    let image = $env.TEST_POSTGRES_IMAGE
    checked 'Checking the plugin test image' podman image exists $image | ignore
    (
        checked 'Starting the profile server' podman run --detach --name $container
            --tmpfs /var/lib/postgresql:rw,size=1g
            --env POSTGRES_USER=plugin_profile --env POSTGRES_PASSWORD=plugin-profile-only
            $image postgres -c shared_preload_libraries=pg_duckdb
            -c duckdb.unsafe_allow_execution_inside_functions=on
    ) | ignore
    try {
        let ready = poll {||
            (podman exec $container pg_isready --host 127.0.0.1 --username plugin_profile | complete).exit_code == 0
        } {interval: 200ms, max_attempts: 100}
        assert $ready 'The profile server did not start'
        let file = $env.DEVENV_ROOT | path join plugin tests profile scan.sql
        let text = profile-sql $container $file $samples $warmups
        let report = $text | lines | where $it starts-with '{' | last | from json
        let cases = $report.cases
        # Every path must read the same rows as the DuckDB reference.
        for shape in [narrow wide] {
            let group = $cases | where shape == $shape
            assert equal (
                $group
                | get prefix
                | uniq
                | length
            ) 1 $'($shape) paths read different rows'
            assert equal ($group | get distinct_checksums | uniq) [1] $'($shape) path checksums vary between samples'
            let rows = $group | where label != engine
            assert equal (
                $rows
                | get checksum
                | uniq
                | length
            ) 1 $'($shape) reader, view and foreign table read different values'
            assert equal ($group | get n | uniq) [$samples] $'($shape) lacks the requested samples'
        }
        podman exec $container psql --no-psqlrc --username plugin_profile --dbname postgres --command 'CREATE DATABASE profile_conversion'
        | complete
        | check-result 'Creating the conversion database'
        | ignore
        let conversion_file = $env.DEVENV_ROOT | path join plugin tests profile conversion.sql
        let conversion = (profile-sql
            $container
            $conversion_file
            $samples
            $warmups
            profile_conversion
        )
        | lines
        | where $it starts-with '{'
        | last
        | from json
        for group in [$conversion.conversion $conversion.in_list] {
            assert equal ($group | get n | uniq) [$samples] 'A conversion or IN-list case lacks the requested samples'
        }
        $report | merge $conversion | to json | write-text ($output | path join result.json)
        print ($conversion.conversion | select label n median_ms p95_ms stddev_ms)
        print ($conversion.in_list | select size n median_ms p95_ms max_ms)
        let engine = $cases | where shape == narrow and label == engine | first | get median_ms
        $cases
        | sort-by shape ord
        | select shape label n min_ms median_ms p95_ms max_ms stddev_ms
        | to md --pretty
        | write-text ($output | path join table.md)
        print (
            $cases
            | sort-by shape ord
            | select shape label n min_ms median_ms p95_ms max_ms stddev_ms
        )
        print $'Profile report: ($output)/result.json. Engine-only narrow median: ($engine) ms'
    } finally {
        podman kill --signal INT $container | complete | ignore
        poll {|| (podman inspect --format '{{.State.Running}}' $container | complete).stdout | str trim | $in == 'false' } {interval: 100ms, max_attempts: 30} | ignore
        podman rm --volumes $container | complete | ignore
    }
}

# Profile joins and embeds over foreign tables outside the gate. Each plan runs in one backend.
def 'main profile-join' [
    --samples: int = 20 # Timed iterations of each case after the warmups
    --warmups: int = 1 # Discarded iterations that load the engine and caches
]: nothing -> nothing {
    assert ($samples >= 5) 'Use at least five samples per case'
    let output = mktemp --directory --tmpdir-path /tmp/pi plugin-join.XXXXXX
    let container = $'plugin-join-(random uuid)'
    let image = $env.TEST_POSTGRES_IMAGE
    checked 'Checking the plugin test image' podman image exists $image | ignore
    (
        checked 'Starting the join profile server' podman run --detach --name $container
            --tmpfs /var/lib/postgresql:rw,size=1g
            --env POSTGRES_USER=plugin_profile --env POSTGRES_PASSWORD=plugin-profile-only
            $image postgres -c shared_preload_libraries=pg_duckdb
            -c duckdb.unsafe_allow_execution_inside_functions=on
    ) | ignore
    try {
        let ready = poll {||
            (podman exec $container pg_isready --host 127.0.0.1 --username plugin_profile | complete).exit_code == 0
        } {interval: 200ms, max_attempts: 100}
        assert $ready 'The join profile server did not start'
        let file = $env.DEVENV_ROOT | path join plugin tests profile join.sql
        let report = profile-sql $container $file $samples $warmups
        | lines
        | where $it starts-with '{'
        | last
        | from json
        let cases = $report.cases
        for shape in [join embed] {
            let group = $cases | where shape == $shape
            assert equal (
                $group
                | get result
                | uniq
                | length
            ) 1 $'($shape) plans or sources read different results'
            assert equal ($group | get distinct_results | uniq) [1] $'($shape) results vary between samples'
            assert equal ($group | get n | uniq) [$samples] $'($shape) lacks the requested samples'
        }
        $report | to json | write-text ($output | path join result.json)
        let table = $cases
        | where source == fdw
        | select shape plan n median_ms p95_ms max_ms parent_calls_max child_calls_max
        $table | to md --pretty | write-text ($output | path join table.md)
        print $table
        print $'Join profile report: ($output)/result.json'
    } finally {
        podman kill --signal INT $container | complete | ignore
        poll {|| (podman inspect --format '{{.State.Running}}' $container | complete).stdout | str trim | $in == 'false' } {interval: 100ms, max_attempts: 30} | ignore
        podman rm --volumes $container | complete | ignore
    }
}

# Run SQL in one backend and report that backend's peak resident size from the container's /proc.
def peak-memory [container: string, statements: string]: nothing -> record {
    let probe = $env.DEVENV_ROOT | path join plugin tests profile peak.sh
    let run = $statements
    | (
        timeout --signal=TERM 300s podman exec --interactive $container sh -c (read-text $probe)
    )
    | complete
    let peak_kb = $run | check-result 'Measuring backend memory' | str trim | into int
    {peak_kb: $peak_kb}
}

# Check that a large scan, a repeat scan and a cancelled scan keep backend memory bounded.
def 'main profile-memory' [
    --limit-mb: int = 60 # Highest accepted peak for a one-million-row scan at work_mem 4 MB
]: nothing -> nothing {
    let output = mktemp --directory --tmpdir-path /tmp/pi plugin-memory.XXXXXX
    let container = $'plugin-memory-(random uuid)'
    let image = $env.TEST_POSTGRES_IMAGE
    checked 'Checking the plugin test image' podman image exists $image | ignore
    (
        checked 'Starting the memory profile server' podman run --detach --name $container
            --tmpfs /var/lib/postgresql:rw,size=2g
            --env POSTGRES_USER=plugin_profile --env POSTGRES_PASSWORD=plugin-profile-only
            $image postgres -c shared_preload_libraries=pg_duckdb
            -c duckdb.unsafe_allow_execution_inside_functions=on
    ) | ignore
    try {
        let ready = poll {||
            (podman exec $container pg_isready --host 127.0.0.1 --username plugin_profile | complete).exit_code == 0
        } {interval: 200ms, max_attempts: 100}
        assert $ready 'The memory profile server did not start'
        let prepare = $env.DEVENV_ROOT | path join plugin tests profile memory.sql
        read-text $prepare
        | (
            timeout --signal=TERM 300s podman exec --interactive $container psql --no-psqlrc --set=ON_ERROR_STOP=1 --username plugin_profile --dbname postgres
        )
        | complete
        | check-result 'Preparing the memory profile'
        | ignore
        let scan = 'SET work_mem = \'4MB\'; SELECT count(*), sum(id) FROM public.mem_fdw;'
        let first = peak-memory $container $scan
        let twice = peak-memory $container ($scan + ' ' + $scan)
        let cancelled = peak-memory $container 'SET work_mem = \'4MB\'; SET statement_timeout = \'40ms\'; SELECT count(*) FROM public.mem_fdw; RESET statement_timeout; SELECT count(*), sum(id) FROM public.mem_fdw;'
        let report = {
            limit_mb: $limit_mb
            first_scan_mb: ($first.peak_kb / 1024)
            repeated_scan_mb: ($twice.peak_kb / 1024)
            cancelled_then_scan_mb: ($cancelled.peak_kb / 1024)
        }
        $report | to json | write-text ($output | path join result.json)
        print $report
        assert ($first.peak_kb < $limit_mb * 1024) $'A one-million-row scan exceeded ($limit_mb) MB'
        # The first scan loads DuckDB and its extensions, so repeat and cancelled runs must not exceed it by more than ten percent.
        assert ($twice.peak_kb < $first.peak_kb * 1.1) 'A second scan in the same backend raised the peak by more than ten percent'
        assert ($cancelled.peak_kb < $first.peak_kb * 1.2) 'A cancelled scan raised the later peak by more than twenty percent'
        print $'Memory report: ($output)/result.json'
    } finally {
        podman kill --signal INT $container | complete | ignore
        poll {|| (podman inspect --format '{{.State.Running}}' $container | complete).stdout | str trim | $in == 'false' } {interval: 100ms, max_attempts: 30} | ignore
        podman rm --volumes $container | complete | ignore
    }
}

# Show the native plugin verification commands.
def main []: nothing -> nothing {
    help main
}
