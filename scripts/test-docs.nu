#!/usr/bin/env nu

# Verify documentation references against the repository metadata.
use std/assert
use lib.nu [fail]

let directory = ^mktemp --directory
let document = $directory | path join reference.md

try {
    for case in [
        {name: 'current references' text: 'Chart value `cnpg.image`, path `nix/lib/default.nix`, task `docs:lint:book`' valid: true}
        {name: 'generated path' text: '`plugin/compile_commands.json`' valid: true}
        {name: 'external names' text: '`rbac.can` `duckdb:ducklake` `/rpc/files` `postgrest.pre_request` `sync.json`' valid: true}
        {name: 'path glob' text: '`plugin/tests/*/sql`' valid: true}
        {name: 'missing path' text: '`nix/absent.nix`' valid: false}
        {name: 'missing task' text: '`tools:lint:absent`' valid: false}
        {name: 'missing chart value' text: 'Chart value `cnpg.absent`' valid: false}
        {name: 'current migration' text: 'Migration 37' valid: true}
        {name: 'missing migration' text: 'Migration 99' valid: false}
        {name: 'current migrations' text: 'Migrations 1 and 37' valid: true}
        {name: 'missing migration in a list' text: 'Migrations 1 and 99' valid: false}
        {name: 'missing migration after comma' text: 'Migrations 1, 37, and 99' valid: false}
        {name: 'missing timestamp migration' text: '`20261226000000_missing.sql`' valid: false}
        {name: 'current migration file' text: '`00067_scope_checks.sql`' valid: true}
        {name: 'missing migration file' text: '`00067_remove_compatibility.sql`' valid: false}
    ] {
        $case.text | save --force $document
        let result = ^nu --no-config-file scripts/docs.nu lint references $document | complete
        assert equal ($result.exit_code == 0) $case.valid $case.name
    }
    for case in [
        {name: 'project schemas' text: 'sync: {config: {projects: {default: {schemas: {test: {}}}}}}' valid: true}
        {name: 'empty projects' text: 'sync: {config: {projects: {}}}' valid: true}
        {name: 'flat schemas' text: 'sync: {config: {schemas: {test: {}}}}' valid: false}
        {name: 'mixed config' text: 'sync: {config: {projects: {}, schemas: {}}}' valid: false}
        {name: 'missing project schemas' text: 'sync: {config: {projects: {default: {}}}}' valid: false}
        {name: 'missing projects' text: 'sync: {config: {}}' valid: false}
        {name: 'null config' text: 'sync: {config: null}' valid: false}
        {name: 'invalid project type' text: 'sync: {config: {projects: {default: []}}}' valid: false}
        {name: 'invalid projects type' text: 'sync: {config: {projects: []}}' valid: false}
        {name: 'invalid schemas type' text: 'sync: {config: {projects: {default: {schemas: []}}}}' valid: false}
        {name: 'unrelated YAML' text: 'auth: {anonRole: anon}' valid: true}
        {name: 'sync without config' text: 'sync: {replicas: 2}' valid: true}
    ] {
        $'```yaml(char nl)($case.text)(char nl)```' | save --force $document
        let result = ^nu --no-config-file scripts/docs.nu lint examples $document | complete
        assert equal ($result.exit_code == 0) $case.valid $case.name
        if not $case.valid {
            assert ($result.stderr | str contains $document) $case.name
        }
    }
    "```text\nsync: {config: {schemas: {}}}\n```" | save --force $document
    let result = ^nu --no-config-file scripts/docs.nu lint examples $document | complete
    assert equal $result.exit_code 0 'ignore non-YAML fences'
    "```yaml\nauth: {}\n```\n\n```yml\nsync: {config: {schemas: {}}}\n```" | save --force $document
    let result = ^nu --no-config-file scripts/docs.nu lint examples $document | complete
    assert ($result.exit_code != 0) 'check every YAML fence'
    assert ($result.stderr | str contains 'YAML example 2') 'identify the invalid fence'
    rm --recursive $directory
} catch {|err|
    rm --recursive $directory
    fail $err.msg
}
