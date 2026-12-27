use std/assert
use lib.nu [
    check-result
    dbos-migrate
    fail
    git-root
    goose-up
    read-text
    run-sql
    test-url
]

# The schemas that the console migrations of the application database own.
const APPLICATION_SCHEMAS = [
    access
    api
    backends
    config
    data_proxy
    postgrest
    rbac
    rls
    schemas
    syncs
]

# Create the request roles that the migrations grant to, and every role of the rules, when the cluster lacks them.
def ensure-roles [admin: string]: nothing -> nothing {
    let rules = try {
        open (git-root | path join migrations rbac.json)
    } catch {|err|
        fail $'Cannot read migrations/rbac.json: ($err.msg)'
    }
    let roles = $rules
    | get roles.name
    | prepend [anon dp_api migration_signer]
    | uniq
    | each {|name| "'" + $name + "'" }
    | str join ', '

    "
    DO $$
    DECLARE
        role_name text;
    BEGIN
        -- Checks run in parallel and roles belong to the cluster, so one session creates them at a time.
        PERFORM pg_advisory_xact_lock(hashtext('migrations-request-roles'));
        FOREACH role_name IN ARRAY ARRAY[__ROLES__]
        LOOP
            IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = role_name) THEN
                EXECUTE format('CREATE ROLE %I NOLOGIN', role_name);
            END IF;
            EXECUTE format('ALTER ROLE %I SET statement_timeout = %L', role_name, '15s');
        END LOOP;
        IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'serving') THEN
            CREATE ROLE serving LOGIN NOINHERIT;
        END IF;
    END
    $$;"
    | str replace __ROLES__ $roles
    | run-sql $admin
}

# Migrate one scratch database of the PostgreSQL test server, optionally to a version.
def migrate [database: string, --to: int]: nothing -> nothing {
    let port = $env.TEST_POSTGRES_PORT
    let url = test-url $database $port
    (
        'DROP DATABASE IF EXISTS ' + $database + ' WITH (FORCE); CREATE DATABASE ' + $database + ';'
    )
    | run-sql (test-url postgres $port)
    ensure-roles (test-url postgres $port)
    'CREATE EXTENSION IF NOT EXISTS pg_duckdb;' | run-sql $url
    dbos-migrate $url

    if $to == null {
        goose-up console $url
    } else {
        goose-up console $url --to $to
    }
}

# Drop the named scratch databases and no other database. Checks run in parallel, so each drops only its own.
def cleanup [...databases: string]: nothing -> nothing {
    $databases
    | each {|name| 'DROP DATABASE IF EXISTS ' + $name + ' WITH (FORCE);' }
    | str join (char nl)
    | run-sql (test-url postgres $env.TEST_POSTGRES_PORT)
}

# Run one query and return its rows as text, one row for each line.
def run-query [url: string, query: string]: nothing -> string {
    let result = psql $url --no-psqlrc --quiet --tuples-only --no-align --command $query | complete
    if $result.exit_code != 0 {
        fail $'Query on ($url) failed: ($result.stderr | str trim)'
    }
    $result.stdout
}

# Return the commit that the checks compare with: the merge base with origin/main, or main.
def main-reference []: nothing -> string {
    let base = git -C (git-root) merge-base HEAD origin/main | complete

    if $base.exit_code == 0 {
        $base.stdout | str trim
    } else {
        'main'
    }
}

# Return the migration files that this branch adds against the main branch.
def new-migrations []: nothing -> list<string> {
    git -C (git-root) diff --name-only --diff-filter=A (main-reference) -- 'migrations/*/*.sql'
    | complete
    | check-result 'Listing the new migration files'
    | lines
    | compact --empty
}

# Dump the application schemas that exist as one statement for each item, without owners, privileges and the random restrict key.
def dump-schema [url: string]: nothing -> list<string> {
    let names = $APPLICATION_SCHEMAS | each {|name| "'" + $name + "'" } | str join ', '
    let existing = run-query $url ("SELECT nspname FROM pg_namespace WHERE nspname IN (" + $names + ")") | lines | compact --empty
    let schemas = $existing | each {|name| [--schema $name] } | flatten
    pg_dump --schema-only --no-owner --no-privileges ...$schemas $url
    | complete
    | check-result 'Dumping the schema'
    | lines
    | where not ($it starts-with \restrict) and not ($it starts-with \unrestrict) and not ($it starts-with '--')
    | str join (char nl)
    | split row (char nl | $in + (char nl))
    | str trim
    | compact --empty
}

# Check the checksums and the manifest of the migration files.
def "main lint checksums" []: nothing -> nothing {
    let root = git-root
    let manifest = $root | path join migrations SHA256SUMS
    sha256sum --check --strict --quiet $manifest
    | complete
    | check-result 'Checking migration checksums'
    | ignore

    let expected = read-text $manifest | lines | compact --empty | sort
    let actual = glob ($root | path join migrations '*' '*.sql')
    | each {|file| $file | path relative-to $root }
    | sort
    let listed = $expected | each {|line| $line | split row '  ' | last } | sort
    let unlisted = $actual | where $it not-in $listed
    let missing = $listed | where $it not-in $actual
    assert ($missing | is-empty) $'Listed migration files are missing: ($missing | str join ", ")'
    assert ($unlisted | is-empty) $'Migration files missing from SHA256SUMS: ($unlisted | str join ", ")'
}

# Lint the migrations that are new against main with squawk, or with --history count the findings of every migration.
def "main lint squawk" [
    --history # Count the findings of every migration by rule and never fail
]: nothing -> nothing {
    let root = git-root

    if $history {
        let run = squawk --config ($root | path join migrations .squawk.toml) --reporter json ...(glob ($root | path join migrations '*' '*.sql')) | complete
        if ($run.stdout | is-empty) { fail $'squawk gave no report: ($run.stderr | str trim)' }
        let findings = try {
            $run.stdout | from json
        } catch {|err| fail $'Invalid squawk JSON report: ($err.msg)' }
        $findings | group-by rule_name | transpose rule found | update found {|row| $row.found | length } | sort-by found --reverse | print
        return
    }

    let files = new-migrations | each {|file| $root | path join $file }

    if ($files | is-empty) {
        print 'No new migration files to lint'
    } else {
        let result = squawk --config ($root | path join migrations .squawk.toml) ...$files | complete
        print $result.stdout
        if $result.exit_code != 0 {
            fail $'squawk found problems in the new migrations: ($result.stderr | str trim)'
        }
    }
}

# Remove the comments, the dollar-quoted bodies and the single-quoted strings of SQL text, so a search sees only statements.
def strip-literals []: string -> string {
    let bare = $in
    | str replace --all --regex '(?s)/\*.*?\*/|--[^\n]*' ''
    let tags = $bare | parse --regex '(\$[A-Za-z_]*\$)' | get capture0 | uniq

    $tags
    | reduce --fold $bare {|tag, text|
        let quoted = $tag | str replace --all '$' \$
        $text | str replace --all --regex ('(?s)' + $quoted + '.*?' + $quoted) ''
    }
    | str replace --all --regex "'(?:[^']|'')*'" ''
}

# Tell whether the Up part of a migration runs rbac.install or rbac.apply as a statement. A call in a comment, a string, a function body or a Down part does not count.
def calls-rbac-install []: string -> bool {
    parse "{first}-- +goose Down{_}"
    | get 0.first
    | strip-literals
    | $in =~ '(?i)\b(select|call)\s+rbac\.(install|apply)\s*\('
}

# Require a new migration that calls rbac.install or rbac.apply when migrations/rbac.json changed against main.
def "main lint rbac" []: nothing -> nothing {
    let root = git-root
    let changed = git -C $root diff --name-only (main-reference) -- migrations/rbac.json
    | complete
    | check-result 'Listing the changed rules'
    | lines
    | compact --empty

    if ($changed | is-empty) {
        return
    }

    let applying = new-migrations
    | where (read-text ($root | path join $it) | calls-rbac-install)

    assert ($applying | is-not-empty) 'migrations/rbac.json changed, so add a migration that calls rbac.install. Goose runs each file once.'
}

# Lint the table comments of the migrated schema with tbls.
def "main lint tbls" []: nothing -> nothing {
    let config = git-root | path join migrations .tbls.yaml
    try {
        migrate lint_tbls
        let result = tbls lint --config $config --dsn ((test-url lint_tbls $env.TEST_POSTGRES_PORT) + '?sslmode=disable') | complete
        print $result.stdout
        if $result.exit_code != 0 {
            fail $'tbls found problems: ($result.stdout | str trim) ($result.stderr | str trim)'
        }
    } catch {|err|
        cleanup lint_tbls
        fail $err.msg
    }
    cleanup lint_tbls
}

# List the schema, relation, function and procedure that have no comment, in a scratch database or at --url.
def "main lint comments" [
    --url: string # Check the application database at this address instead of a migrated scratch database
]: nothing -> nothing {
    let schemas = $APPLICATION_SCHEMAS | each {|name| "'" + $name + "'" } | str join ', '
    let query = [
        "SELECT 'schema ' || n.nspname FROM pg_namespace AS n"
        (
            "WHERE n.nspname IN (" + $schemas + ") AND obj_description(n.oid, 'pg_namespace') IS NULL"
        )
        "UNION ALL"
        "SELECT 'relation ' || n.nspname || '.' || c.relname"
        "FROM pg_class AS c INNER JOIN pg_namespace AS n ON c.relnamespace = n.oid"
        (
            "WHERE n.nspname IN (" + $schemas + ") AND c.relkind IN ('r', 'p', 'v', 'f')"
        )
        "AND NOT (n.nspname = 'rbac' AND c.relname = 'roles')"
        "AND obj_description(c.oid, 'pg_class') IS NULL"
        "UNION ALL"
        "SELECT 'function ' || n.nspname || '.' || p.proname || '(' || pg_get_function_identity_arguments(p.oid) || ')'"
        "FROM pg_proc AS p INNER JOIN pg_namespace AS n ON p.pronamespace = n.oid"
        (
            "WHERE n.nspname IN (" + $schemas + ") AND obj_description(p.oid, 'pg_proc') IS NULL"
        )
        "AND NOT EXISTS (SELECT FROM pg_depend AS d WHERE d.objid = p.oid AND d.deptype = 'e')"
        "ORDER BY 1"
    ] | str join (char nl)

    if $url != null {
        let missing = run-query $url $query | lines | compact --empty
        assert ($missing | is-empty) $'Objects without a comment:(char nl)($missing | str join (char nl))'
        return
    }

    try {
        migrate lint_comments
        let missing = run-query (test-url lint_comments $env.TEST_POSTGRES_PORT) $query
        | lines
        | compact --empty
        assert ($missing | is-empty) $'Objects without a comment:(char nl)($missing | str join (char nl))'
    } catch {|err|
        cleanup lint_comments
        fail $err.msg
    }
    cleanup lint_comments
}

# Show what a migration changes, and with --comments-only require that it changes only comments.
def "main diff" [
    --version: int # Version to compare with the version before it. Defaults to the latest console file.
    --comments-only # Fail when the migration changes anything except COMMENT statements
]: nothing -> nothing {
    let latest = if $version == null {
        glob (git-root | path join migrations console '*.sql')
        | each {|file| $file | path basename }
        | sort
        | last
        | parse '{number}_{name}'
        | get number
        | first
        | into int
    } else {
        $version
    }

    try {
        migrate diff_before --to ($latest - 1)
        migrate diff_after --to $latest
        let before = dump-schema (test-url diff_before $env.TEST_POSTGRES_PORT)
        let after = dump-schema (test-url diff_after $env.TEST_POSTGRES_PORT)
        let added = $after | where $it not-in $before
        let removed = $before | where $it not-in $after
        print $'Migration ($latest): ($added | length) statements added, ($removed | length) removed'

        if $comments_only {
            let outside = $added ++ $removed | where not ($it starts-with 'COMMENT ON')
            assert ($outside | is-empty) $'Migration ($latest) changes more than comments:(char nl)($outside | first 5 | str join (char nl))'
        }
    } catch {|err|
        cleanup diff_before diff_after
        fail $err.msg
    }
    cleanup diff_before diff_after
}

# Run a subcommand of the migration checks.
def main []: nothing -> nothing {
    print 'Run a subcommand: lint checksums, lint squawk, lint rbac, lint tbls, lint comments or diff.'
}
