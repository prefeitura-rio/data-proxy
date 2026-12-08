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

const APPLICATION_SCHEMAS = [console config data_proxy rbac access]
const SCRATCH = [lint_comments lint_tbls diff_before diff_after]

# Create the request roles that the migration grants name, when the cluster lacks them.
def ensure-roles [admin: string]: nothing -> nothing {
    "
    DO $$
    DECLARE
        role_name text;
    BEGIN
        FOREACH role_name IN ARRAY ARRAY['anon', 'dp_api', 'migration_signer']
        LOOP
            IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = role_name) THEN
                EXECUTE format('CREATE ROLE %I NOLOGIN', role_name);
            END IF;
        END LOOP;
    END
    $$;"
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

# Drop the scratch databases of these checks, and no other database.
def cleanup []: nothing -> nothing {
    $SCRATCH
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

# Return the migration files that this branch adds against the main branch.
def new-migrations []: nothing -> list<string> {
    let root = git-root
    let base = git -C $root merge-base HEAD origin/main | complete
    let reference = if $base.exit_code == 0 {
        $base.stdout | str trim
    } else {
        'main'
    }

    git -C $root diff --name-only --diff-filter=A $reference -- 'migrations/*/*.sql'
    | complete
    | check-result 'Listing the new migration files'
    | lines
    | compact --empty
}

# Dump the application schemas as one statement for each item, without owners, privileges and the random restrict key.
def dump-schema [url: string]: nothing -> list<string> {
    let schemas = $APPLICATION_SCHEMAS | each {|name| [--schema $name] } | flatten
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
def 'main lint checksums' []: nothing -> nothing {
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

# Lint the migrations that are new against main with squawk.
def 'main lint squawk' []: nothing -> nothing {
    let root = git-root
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

# Lint the table comments of the migrated schema with tbls.
def 'main lint tbls' []: nothing -> nothing {
    let config = git-root | path join migrations .tbls.yml
    try {
        migrate lint_tbls
        let result = tbls lint --config $config --dsn ((test-url lint_tbls $env.TEST_POSTGRES_PORT) + '?sslmode=disable') | complete
        print $result.stdout
        if $result.exit_code != 0 {
            fail $'tbls found problems: ($result.stdout | str trim) ($result.stderr | str trim)'
        }
    } catch {|err|
        cleanup
        fail $err.msg
    }
    cleanup
}

# List the schema, relation, function and procedure that have no comment.
def 'main lint comments' []: nothing -> nothing {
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

    try {
        migrate lint_comments
        let missing = run-query (test-url lint_comments $env.TEST_POSTGRES_PORT) $query
        | lines
        | compact --empty
        assert ($missing | is-empty) $'Objects without a comment:(char nl)($missing | str join (char nl))'
    } catch {|err|
        cleanup
        fail $err.msg
    }
    cleanup
}

# Show what a migration changes, and with --comments-only require that it changes only comments.
def 'main diff' [
    --version: int # Version to compare with the version before it. Defaults to the latest console file.
    --comments-only # Fail when the migration changes anything except COMMENT statements
]: nothing -> nothing {
    let latest = if $version == null {
        glob (git-root | path join migrations console '*.sql')
        | path basename
        | sort
        | last
        | split row _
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
        cleanup
        fail $err.msg
    }
    cleanup
}

# Run a subcommand of the migration checks.
def main []: nothing -> nothing {
    print 'Run a subcommand: lint checksums, lint squawk, lint tbls, lint comments or diff.'
}
