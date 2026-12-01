#!/usr/bin/env nu

# Promote an approved chart without overriding a newer release.

use lib.nu [checked fail]

try {
    let version = $env.VERSION

    if $version !~ ^\d+\.\d+\.\d+$ { fail 'VERSION must be a complete chart version' }

    let repository = $env.CI_REPOSITORY? | default ($env.GITHUB_REPOSITORY?)

    if ($repository | is-empty) { fail 'The repository is required' }

    let owner = $repository | parse '{owner}/{repository}' | get 0.owner

    let registry = $env.CI_REGISTRY? | default ghcr.io

    let token = $env.CI_REGISTRY_TOKEN? | default ($env.GITHUB_TOKEN?)

    let registry_user = $env.CI_REGISTRY_USER? | default ($env.GITHUB_ACTOR?)

    if ($token | is-not-empty) {
        $token | (checked
            'Authenticate chart registry'
            crane
            auth
            login
            $registry
            --username
            $registry_user
            --password-stdin
        ) | ignore
    }

    let address = $'($registry)/($owner)/charts/data-proxy'

    let tags = checked 'List chart tags' crane ls $address | lines | par-each {|tag| {
        tag: $tag
        digest: (checked 'Read chart digest' crane digest $'($address):($tag)' | str trim)
    } }

    let versions = $tags | where tag =~ ^\d+\.\d+\.\d+$

    let newest = $versions | get tag | sort-by {|tag| $tag | split row . | each {|part| $part | into int | fill --width 8 --alignment right --character 0 } | str join . } | last --strict 1 | get --optional 0

    let production_digest = $tags | where tag == prod | get --optional 0.digest

    let current = if $production_digest == null {
        null
    } else {
        $versions | where digest == $production_digest | get --optional 0.tag
    }

    if ($tags | where tag == $version | is-empty) { fail $'Chart ($version) is not published' }

    let summary = if ($env.LATEST_ONLY? | default 'false') == 'true' and $newest != $version {
        $'Skipped: ($version) is not the newest chart. The newest is ($newest).'
    } else {
        (checked
            'Move production chart tag'
            crane
            tag
            $'($address):($version)'
            prod
        ) | ignore
        $'prod: ($current | default none) to ($version)'
    }

    if ($env.GITHUB_STEP_SUMMARY? | is-empty) {
        print $summary
    } else {
        $summary + (char nl) | save --append $env.GITHUB_STEP_SUMMARY
    }
} catch {|err|
    fail $'Promote an approved chart without overriding a newer release: ($err.msg)'
}
