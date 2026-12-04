#!/usr/bin/env nu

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
    | where ($it.pre == '' and $it.build == '')
    | sort --reverse
    | each {|version| $'v($version)' }
    | if 'latest' in $names { prepend latest } else { }
    | to json
    | save --force _site/versions.json
} catch {|err|
    fail $'List published documentation versions: ($err.msg)'
}
