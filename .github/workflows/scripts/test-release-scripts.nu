#!/usr/bin/env nu

# Check the release image selection, the step output format and the registry context.

use std/assert
use ../../../scripts/lib.nu IMAGES
use lib.nu [registry-context write-outputs]

# Exercise the same changed-file matching that the release planner consumes.
let cases = [[name files images];
    [containerfile [Containerfile.postgres] [postgres]]
    [context-policy [.dockerignore] [postgres]]
    [source [plugin/src/plan.c] [postgres]]
    [header [plugin/src/pg_data_proxy.h] [postgres]]
    [build [plugin/Makefile] [postgres]]
    [extension-migration [plugin/pg_data_proxy--1.0.0.sql] [postgres]]
    [extension-control [plugin/pg_data_proxy.control] [postgres]]
    [sql-regression [plugin/tests/regress/sql/scan.sql] []]
    [http-test [plugin/tests/postgrest/counts.hurl] []]
    [development-profile [plugin/devenv.nix] []]
    [nix-package [plugin/package.nix] []]
    [documentation [docs/dev/plugin.md] []]
    [unrelated-prefix [plugin/src-backup/file.c] []]
    [console-migration [migrations/console/00038_pg_data_proxy.sql] [sync]]
    [combined-change [plugin/src/request.c sync/src/sync/views/stages.py] [postgres sync]]
]

for case in $cases {
    let actual = $IMAGES
    | where ($case.files | any {|file| $file =~ $it.change_pattern })
    | get id
    | sort
    assert equal $actual $case.images $case.name
}
print $'Release image selection: ($cases | length) cases passed'

# Check the step outputs and the registry context that the release scripts share.
let scratch = mktemp --directory
let outputs = $scratch | path join outputs

with-env {CI_OUTPUT_FILE: $outputs} { {skip: 'true' tag: ''} | write-outputs }
assert equal (try { open --raw $outputs }) $'skip=true(char nl)tag=(char nl)' 'write-outputs writes key=value lines'

let environment = {
    CI_REPOSITORY: prefeitura-rio/data-proxy
    GITHUB_REPOSITORY: other/other
    CI_REGISTRY_USER: ci
    GITHUB_ACTOR: actor
}
let context = with-env $environment { registry-context }
assert equal $context.owner prefeitura-rio 'registry-context prefers CI_REPOSITORY'
assert equal $context.user ci 'registry-context prefers CI_REGISTRY_USER'
assert error { with-env {CI_REPOSITORY: norepository} { registry-context } } 'registry-context rejects a repository without an owner'

try { rm --recursive --force $scratch }
print 'Step outputs and registry context: 4 cases passed'
