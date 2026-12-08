#!/usr/bin/env nu

use std/assert
use ../../../scripts/lib.nu [IMAGES read-data read-text]

# Exercise the same changed-file matching that the release planner consumes.
let cases = [[name files images];
    [containerfile [Containerfile.postgres] [postgres]]
    [context-policy [.dockerignore] [postgres]]
    [source [plugin/src/predicates.c] [postgres]]
    [header [plugin/src/wire.h] [postgres]]
    [build [plugin/xmake.lua] [postgres]]
    [module [plugin/modules/postgres.lua] [postgres]]
    [extension-migration [plugin/pg_data_proxy--1.0.0.sql] [postgres]]
    [extension-control [plugin/pg_data_proxy.control] [postgres]]
    [compiled-unit-test [plugin/tests/unit/wire_test.c] [postgres]]
    [sql-regression [plugin/tests/regress/sql/scan.sql] []]
    [http-test [plugin/tests/regress/http/counts.hurl] []]
    [development-profile [plugin/devenv.nix] []]
    [nix-package [plugin/package.nix] []]
    [documentation [docs/dev/plugin.md] []]
    [unrelated-prefix [plugin/src-backup/file.c] []]
    [console-migration [migrations/console/00038_pg_data_proxy.sql] [sync]]
    [combined-change [plugin/src/wire.c sync/src/sync/views/stages.py] [postgres sync]]
]

for case in $cases {
    let actual = $IMAGES
    | where {|image| $case.files | any {|file| $file =~ $image.change_pattern } }
    | get id
    | sort
    assert equal $actual $case.images $case.name
}
print $'Release image selection: ($cases | length) cases passed'

# Verify that the update manager extracts and replaces both pinned tool fields.
let managers = read-data renovate.json | get customManagers | where depNameTemplate == xmake-io/xmake
assert equal ($managers | length) 1 'xmake needs one version-and-digest update manager'
let manager = $managers | first
let pattern = $manager.matchStrings | first
let containerfile = read-text Containerfile.postgres
let pins = $containerfile | parse --regex $pattern
assert equal ($pins | length) 1 'extract the current xmake version and checksum together'
let pin = $pins | first
assert ($pin.currentValue =~ '^v[0-9]+\.[0-9]+\.[0-9]+$') 'the version must be a valid GitHub release tag'
assert ($pin.currentDigest =~ '^[a-f0-9]{64}$') 'the source digest must be SHA-256'
let replacement = '0000000000000000000000000000000000000000000000000000000000000000'
let changed = $containerfile
| str replace $pin.currentValue v99.0.0
| str replace $pin.currentDigest $replacement
| parse --regex $pattern
| first
assert equal $changed {currentValue: v99.0.0, currentDigest: $replacement} 'replace the tool version and digest together'
print 'xmake version and digest extraction passed'
