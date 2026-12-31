#!/usr/bin/env nu

# Select or promote the chart version of production in the registry.
# PROMOTE_ACTION=next writes the version to promote to the step outputs.
# PROMOTE_ACTION=promote moves the tag prod to VERSION. LATEST_ONLY=true skips a version that is not the newest.

use lib.nu [checked fail registry-context write-outputs]

try {
    let action = $env.PROMOTE_ACTION?

    if $action not-in [next promote] { fail 'PROMOTE_ACTION must be next or promote' }

    let context = registry-context

    if ($context.token | is-not-empty) {
        $context.token | checked 'Authenticate chart registry' crane auth login $context.registry --username $context.user --password-stdin | ignore
    }

    let address = $'($context.registry)/($context.owner)/charts/data-proxy'

    let tags = checked 'List chart tags' crane ls $address
    | lines
    | par-each {|tag|
            {
                tag: $tag
                digest: (checked 'Read chart digest' crane digest $'($address):($tag)' | str trim)
            }
        }

    let versions = $tags | where tag =~ ^\d+\.\d+\.\d+$

    let newest = $versions
    | get tag
    | sort-by {|tag|
            $tag
            | split row .
            | each {|part| $part | into int | fill --width 8 --alignment right --character 0 }
            | str join .
        }
    | last --strict 1
    | get --optional 0

    let digest = $tags | where tag == prod | get --optional 0.digest

    let current = if $digest == null {
        null
    } else {
        $versions | where digest == $digest | get --optional 0.tag
    }

    let version = if $action == next {
        $env.VERSION? | default --empty $newest
    } else {
        $env.VERSION
    }

    if $version == null or $version !~ ^\d+\.\d+\.\d+$ { fail 'VERSION must be a complete chart version' }

    let summary = match $action {
        'next' => {
            {
                version: $version
                current: ($current | default none)
                pending: (($current != $version) | into string)
            }
            | write-outputs

            $'Production runs ($current | default none). The chart to promote is ($version).'
        }
        _ => {
            if ($tags | where tag == $version | is-empty) { fail $'Chart ($version) is not published' }

            if ($env.LATEST_ONLY? | default 'false') == 'true' and $newest != $version {
                $'Skipped: ($version) is not the newest chart. The newest is ($newest).'
            } else {
                checked 'Move production chart tag' crane tag $'($address):($version)' prod | ignore

                $'prod: ($current | default none) to ($version)'
            }
        }
    }

    $summary
    | append ''
    | str join (char nl)
    | if ($env.GITHUB_STEP_SUMMARY? | is-empty) { print --no-newline } else { save --append $env.GITHUB_STEP_SUMMARY }
} catch {|err| fail $'Select or promote the chart version of production: ($err.msg)' }
