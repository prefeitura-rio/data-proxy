#!/usr/bin/env nu

# Write the stable documentation versions and the latest alias of the site to versions.json.

use lib.nu fail

try {
    let names = ls _site
    | where type == dir
    | get name
    | path basename

    $names
    | where ($it | str starts-with v)
    | str substring 1..
    | each {|value| try { $value | into semver } catch { null } }
    | compact
    | where pre == '' and build == ''
    | sort --reverse
    | each {|version| $'v($version)' }
    | if 'latest' in $names { prepend latest } else { }
    | to json
    | save --force _site/versions.json
} catch {|err|
    fail $'List published documentation versions: ($err.msg)'
}
