#!/usr/bin/env nu

# Verify documentation references against the repository metadata.
use std/assert
use lib.nu [fail]

let directory = ^mktemp --directory --tmpdir=/tmp/pi docs-references.XXXXXXXX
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
    ] {
        $case.text | save --force $document
        let result = ^nu --no-config-file scripts/docs.nu lint references $document | complete
        assert equal ($result.exit_code == 0) $case.valid $case.name
    }
    rm --recursive $directory
} catch {|err|
    rm --recursive $directory
    fail $err.msg
}
