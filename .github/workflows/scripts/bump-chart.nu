#!/usr/bin/env nu

use lib.nu [checked fail]

try {
    let repository = $env.CI_REPOSITORY? | default ($env.GITHUB_REPOSITORY?)

    if ($repository | is-empty) { fail 'The repository is required' }

    let registry = $env.CI_REGISTRY? | default ghcr.io

    let registry_user = $env.CI_REGISTRY_USER? | default ($env.GITHUB_ACTOR?)

    $env.CI_REGISTRY_TOKEN?
    | default ($env.GITHUB_TOKEN?)
    | checked 'Authenticate chart registry' helm registry login $registry --username $registry_user --password-stdin
    | ignore

    checked 'Configure release identity' git config user.name ($env.CI_BOT_NAME? | default 'github-actions[bot]') | ignore

    checked 'Configure release email' git config user.email ($env.CI_BOT_EMAIL? | default 'github-actions[bot]@users.noreply.github.com') | ignore

    checked 'Create chart release' cog bump --package helm-v --auto --skip-ci | print
} catch {|err| fail $'Create the chart release commit and tag: ($err.msg)' }
