#!/usr/bin/env nu

# Publish the packaged chart and extract committed release notes.

use lib.nu [checked fail]

try {
    let repository = $env.CI_REPOSITORY? | default ($env.GITHUB_REPOSITORY?)

    if ($repository | is-empty) { fail 'The repository is required' }

    let owner = $repository | parse '{owner}/{repository}' | get 0.owner

    let registry = $env.CI_REGISTRY? | default ghcr.io

    let token = $env.CI_REGISTRY_TOKEN? | default ($env.GITHUB_TOKEN?)

    let registry_user = $env.CI_REGISTRY_USER? | default ($env.GITHUB_ACTOR?)

    let tag = $env.RELEASE_TAG

    $token | (checked
        'Authenticate chart registry'
        helm
        registry
        login
        $registry
        --username
        $registry_user
        --password-stdin
    ) | ignore

    let package = glob packaged/*.tgz | first
    (checked
        'Publish chart'
        helm
        push
        $package
        $'oci://($registry)/($owner)/charts'
    ) | ignore

    let section = open --raw CHANGELOG.md | lines | skip until {|line| ($line | str starts-with $'## ($tag) - ') }

    if ($section | is-empty) { fail $'The committed changelog has no section for ($tag)' }

    mkdir packaged

    $section | skip 1 | take until {|line| $line =~ '^## |^- - -$' } | prepend ($section | first) | str join (char nl) | str trim --right | append "" | str join (char nl) | save --force packaged/notes.md
} catch {|err|
    fail $'Publish the packaged chart and extract committed release notes: ($err.msg)'
}
