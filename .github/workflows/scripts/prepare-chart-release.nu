#!/usr/bin/env nu

# Prepare chart image pins and application versions.

use ../../../scripts/lib.nu IMAGES
use lib.nu fail

try {
    let version = $env.CHART_VERSION

    if $version !~ ^\d+\.\d+\.\d+$ { fail 'CHART_VERSION must be a complete version' }

    let repository = $env.CI_REPOSITORY? | default ($env.GITHUB_REPOSITORY?)

    if ($repository | is-empty) { fail 'The repository is required' }

    let owner = $repository | parse '{owner}/{repository}' | get 0.owner

    let registry = $env.CI_REGISTRY? | default ghcr.io

    let replacements = $IMAGES | each {|image|

        let sha = $env | get --optional $image.sha_env

        if ($sha | is-empty) { fail $'Missing ($image.sha_env)' }

        let name = $env | get --optional $'($image.id | str uppercase)_IMAGE' | default $image.name
        {
            pattern: $image.values_pattern
            line: $'  image: ($registry)/($owner)/($name):($sha)'
        }
    }

    let values = open --raw helm/values.yaml | decode utf-8 | lines | each {|line|

        $replacements | reduce --fold $line {|replacement, value|

            if $value =~ $replacement.pattern { $replacement.line } else { $value }
        }
    }

    for replacement in $replacements {
        if ($values | where $it == $replacement.line | length) == 0 { fail 'An image pin is missing' }
    }

    $values | append "" | str join (char nl) | save --force helm/values.yaml

    let chart = open --raw helm/Chart.yaml | decode utf-8

    $chart | str replace --regex '(?m)^version: .*$' $'version: ($version)' | save --force helm/Chart.yaml

    let listed = git tag --sort=-v:refname | complete

    if $listed.exit_code != 0 { fail $listed.stderr }

    let tag = $listed.stdout | lines | where ($it | str starts-with helm-v) | get --optional 0

    if $tag == null { fail 'The previous Helm release is unknown' }

    let changed = git diff --quiet $tag HEAD -- sync/src/sync | complete

    if $changed.exit_code > 1 { fail $changed.stderr }

    if $changed.exit_code == 1 {
        let current = open --raw sync/src/sync/settings.py | parse --regex 'DBOS_APPLICATION_VERSION: str = "(?<version>[^"]+)"' | first | get version

        if $current !~ ^\d+\.\d+\.\d+$ { fail 'Invalid DBOS application version' }

        let next = $'(($current | parse '{major}.{minor}.{patch}' | get 0.major | into int) + 1).0.0'

        for replacement in [
            {
                file: helm/values.yaml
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

            $lines | each {|line| if $line =~ $replacement.pattern { $replacement.line } else { $line } } | append "" | str join (char nl) | save --force $replacement.file
        }
    }
} catch {|err| fail $'Prepare chart image pins and application versions: ($err.msg)' }
