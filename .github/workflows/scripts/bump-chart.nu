#!/usr/bin/env nu

# Configure the release identity, then bump the chart version, write the changelog and tag the commit.

use lib.nu [checked fail]

try {
    checked 'Configure release identity' git config user.name ($env.CI_BOT_NAME? | default 'github-actions[bot]') | ignore

    checked 'Configure release email' git config user.email ($env.CI_BOT_EMAIL? | default 'github-actions[bot]@users.noreply.github.com') | ignore

    checked 'Create chart release' cog bump --package helm-v --auto --skip-ci | print
} catch {|err| fail $'Create the chart release commit and tag: ($err.msg)' }
