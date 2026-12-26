#!/usr/bin/env nu

# Pin the chart images, set the chart version and bump the DBOS application version when the sync source changed.

use ../../../scripts/lib.nu IMAGES
use lib.nu [checked fail registry-context]

try {
    let version = $env.CHART_VERSION | into semver

    if $version.pre != '' or $version.build != '' { fail 'CHART_VERSION must be a stable version' }

    let context = registry-context

    let replacements = $IMAGES | each {|image|

        let sha_env = $'($image.id | str uppercase)_SHA'
        let sha = $env | get --optional $sha_env

        if ($sha | is-empty) { fail $'Missing ($sha_env)' }

        let name = $env | get --optional $'($image.id | str uppercase)_IMAGE' | default $'data-proxy-($image.id)'
        {
            pattern: $image.values_pattern
            reference: $'($context.registry)/($context.owner)/($name):($sha)'
        }
    }

    let values = open --raw chart/values.yaml
    | decode utf-8
    | lines
    | each {|line|
            $replacements | reduce --fold $line {|replacement, value|
                if $value =~ $replacement.pattern { $value | str replace --regex '^(\s*)image: .*$' $'${1}image: ($replacement.reference)' } else { $value }
            }
        }

    if ($replacements | any {|replacement| not ($values | any {|line| $line | str ends-with $'image: ($replacement.reference)' }) }) { fail 'An image pin is missing' }

    $values | append "" | str join (char nl) | save --force chart/values.yaml

    open --raw chart/Chart.yaml
    | decode utf-8
    | str replace --regex '(?m)^version: .*$' $'version: ($version)'
    | save --force chart/Chart.yaml

    let tag = checked 'List chart releases' git tag --sort=-v:refname
    | lines
    | where ($it | str starts-with helm-v)
    | get --optional 0

    if $tag == null { fail 'The previous Helm release is unknown' }

    let changed = git diff --quiet $tag HEAD -- sync/src/sync | complete

    if $changed.exit_code > 1 { fail $changed.stderr }

    if $changed.exit_code == 1 {
        let current = open --raw sync/src/sync/settings.py
        | lines
        | str trim
        | parse 'DBOS_APPLICATION_VERSION: str = "{version}"'
        | first
        | get version
        | into semver

        if $current.pre != '' or $current.build != '' { fail 'DBOS application version must be stable' }

        let next = $current | semver bump major

        for replacement in [
            {
                file: chart/values.yaml
                pattern: '^\s+applicationVersion: '
                line: $'    applicationVersion: ($next)'
            }
            {
                file: sync/src/sync/settings.py
                pattern: '^\s+DBOS_APPLICATION_VERSION: str = '
                line: $'    DBOS_APPLICATION_VERSION: str = "($next)"'
            }
            {
                file: docs/operations/environment.md
                pattern: '^\| `DBOS_APPLICATION_VERSION` \|'
                line: $'| `DBOS_APPLICATION_VERSION` | `($next)` | DBOS application version. |'
            }
        ] {
            let lines = open --raw $replacement.file | decode utf-8 | lines

            if ($lines | where $it =~ $replacement.pattern | length) != 1 { fail $'Expected one version line in ($replacement.file)' }

            $lines
            | each {|line| if $line =~ $replacement.pattern { $replacement.line } else { $line } }
            | append ''
            | str join (char nl)
            | save --force $replacement.file
        }
    }
} catch {|err| fail $'Prepare chart image pins and application versions: ($err.msg)' }
