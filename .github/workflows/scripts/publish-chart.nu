#!/usr/bin/env nu

use lib.nu [checked fail release-notes]

try {
    let repository = $env.CI_REPOSITORY? | default ($env.GITHUB_REPOSITORY?)

    if ($repository | is-empty) { fail 'The repository is required' }

    let owner = $repository | parse '{owner}/{repository}' | get 0.owner

    let registry = $env.CI_REGISTRY? | default ghcr.io

    let registry_user = $env.CI_REGISTRY_USER? | default ($env.GITHUB_ACTOR?)

    let tag = $env.RELEASE_TAG

    $env.CI_REGISTRY_TOKEN?
    | default ($env.GITHUB_TOKEN?)
    | checked 'Authenticate chart registry' helm registry login $registry --username $registry_user --password-stdin
    | ignore

    checked 'Publish chart' helm push (glob packaged/*.tgz | first) $'oci://($registry)/($owner)/charts' | ignore

    release-notes CHANGELOG.md $tag packaged/notes.md
} catch {|err|
    fail $'Publish the packaged chart and extract committed release notes: ($err.msg)'
}
