#!/usr/bin/env nu

use lib.nu [checked fail]

# Read chart versions and the current production digest from the registry.
export def registry-state []: nothing -> record {
    let repository = $env.CI_REPOSITORY? | default ($env.GITHUB_REPOSITORY?)

    if ($repository | is-empty) { fail 'The repository is required' }

    let owner = $repository | parse '{owner}/{repository}' | get --optional 0.owner

    if ($owner | is-empty) { fail 'The repository must have an owner and name' }

    let registry = $env.CI_REGISTRY? | default ghcr.io

    let token = $env.CI_REGISTRY_TOKEN? | default ($env.GITHUB_TOKEN?)

    let user = $env.CI_REGISTRY_USER? | default ($env.GITHUB_ACTOR?)

    if ($token | is-not-empty) {
        $token | checked 'Authenticate chart registry' crane auth login $registry --username $user --password-stdin | ignore
    }

    let address = $'($registry)/($owner)/charts/data-proxy'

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

    {
        address: $address
        tags: $tags
        newest: $newest
        current: (
            if $digest == null {
                null
            } else {
                $versions | where digest == $digest | get --optional 0.tag
            }
        )
    }
}

def main []: nothing -> string { help main }

def 'main next' []: nothing -> nothing {
    try {
        let state = registry-state

        let version = $env.VERSION? | default --empty $state.newest

        if $version == null or $version !~ ^\d+\.\d+\.\d+$ { fail 'No valid chart version to promote' }

        let destination = $env.CI_OUTPUT_FILE? | default ($env.GITHUB_OUTPUT?)

        {
            version: $version
            current: ($state.current | default none)
            pending: (($state.current != $version) | into string)
        }
        | items {|name, value| $'($name)=($value)' }
        | append ''
        | str join (char nl)
        | if ($destination | is-empty) { print --no-newline } else { save --append $destination }

        $'Production runs ($state.current | default none). The chart to promote is ($version).'
        | append ''
        | str join (char nl)
        | if ($env.GITHUB_STEP_SUMMARY? | is-empty) { print --no-newline } else { save --append $env.GITHUB_STEP_SUMMARY }
    } catch {|err|
        fail $'Select the chart version for production approval: ($err.msg)'
    }
}

def 'main promote' []: nothing -> nothing {
    try {
        let version = $env.VERSION

        if $version !~ ^\d+\.\d+\.\d+$ { fail 'VERSION must be a complete chart version' }

        let state = registry-state

        if ($state.tags | where tag == $version | is-empty) { fail $'Chart ($version) is not published' }

        if ($env.LATEST_ONLY? | default 'false') == 'true' and $state.newest != $version {
            $'Skipped: ($version) is not the newest chart. The newest is ($state.newest).'
        } else {
            checked 'Move production chart tag' crane tag $'($state.address):($version)' prod | ignore

            $'prod: ($state.current | default none) to ($version)'
        }
        | append ''
        | str join (char nl)
        | if ($env.GITHUB_STEP_SUMMARY? | is-empty) { print --no-newline } else { save --append $env.GITHUB_STEP_SUMMARY }
    } catch {|err|
        fail $'Promote an approved chart without overriding a newer release: ($err.msg)'
    }
}
