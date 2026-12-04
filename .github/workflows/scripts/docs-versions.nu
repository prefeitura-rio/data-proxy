#!/usr/bin/env nu

use lib.nu [checked fail]

try {
    let names = checked 'Read published documentation versions' gh api $"repos/($env.GITHUB_REPOSITORY)/contents?ref=gh-pages"
    | from json
    | where type == dir
    | get name
    | append $env.DOCS_DESTINATION
    | uniq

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
    | save --force .github/pages/versions.json
} catch {|err|
    fail $'List published documentation versions: ($err.msg)'
}
