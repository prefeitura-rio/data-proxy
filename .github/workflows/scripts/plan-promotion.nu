#!/usr/bin/env nu

# Select the chart version for production approval.

use lib.nu [checked fail]

try {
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

    let requested = $env.VERSION?

    let version = if ($requested | is-empty) { $newest } else { $requested }

    if $version == null or $version !~ ^\d+\.\d+\.\d+$ { fail 'No valid chart version to promote' }

    let outputs = {
        version: $version
        current: ($current | default none)
        pending: (($current != $version) | into string)
    }

    let destination = $env.CI_OUTPUT_FILE? | default ($env.GITHUB_OUTPUT?)

    let lines = $outputs | items {|name, value| $'($name)=($value)' } | str join (char nl)

    if ($destination | is-empty) {
        print $lines
    } else {
        $lines + (char nl) | save --append $destination
    }

    let summary = $'Production runs ($current | default none). The chart to promote is ($version).'

    if ($env.GITHUB_STEP_SUMMARY? | is-empty) {
        print $summary
    } else {
        $summary + (char nl) | save --append $env.GITHUB_STEP_SUMMARY
    }
} catch {|err| fail $'Select the chart version for production approval: ($err.msg)' }
