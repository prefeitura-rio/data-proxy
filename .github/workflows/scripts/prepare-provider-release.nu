#!/usr/bin/env nu

# Calculate the next provider version, write the changelog commit and tag, and push both to main.

use lib.nu [checked fail provider-version write-outputs]

try {
    let source = $env.GITHUB_SHA

    let head = checked 'Read tested provider commit' git rev-parse HEAD | str trim

    if $head != $source { fail 'Provider preparation must use the tested commit' }

    if (checked 'Check release worktree' git status --porcelain | str trim | is-not-empty) { fail 'Provider preparation requires a clean worktree' }

    checked 'Fetch provider release history' git fetch origin main --tags | ignore

    let main = checked 'Read main commit' git rev-parse origin/main | str trim

    if $main != $source { fail 'Main advanced after provider checks. Start a new run on main' }

    let requested = $env.PROVIDER_RELEASE_TAG?

    let outputs = if ($requested | is-not-empty) {
        if (provider-version $requested | is-empty) or not ($requested | str starts-with v) { fail 'Recovery requires a stable vX.Y.Z provider tag' }

        let ref = $'refs/tags/($requested)'

        checked 'Require an existing provider recovery tag' git show-ref --verify --quiet $ref | ignore

        checked 'Require reviewed provider recovery history' git merge-base --is-ancestor $ref origin/main | ignore

        checked 'Require matching provider files in the recovery tag and tested commit' git diff --quiet $ref $source -- provider | ignore

        {skip: 'false', tag: $requested}
    } else {
        let bump = cog bump --package v --auto --dry-run | complete

        if $bump.exit_code != 0 and not ($bump.stderr | str contains 'No conventional commit found to bump current version') { fail $bump.stderr }

        let tag = $bump.stdout | lines | where ($it | str starts-with v) | get --optional 0

        if $tag == null {
            {skip: 'true', tag: ''}
        } else {
            checked 'Configure release identity' git config user.name 'github-actions[bot]' | ignore

            checked 'Configure release email' git config user.email 'github-actions[bot]@users.noreply.github.com' | ignore

            checked 'Create provider release' cog bump --package v --auto --skip-ci | print

            let tagged = checked 'Read prepared provider commit' git rev-parse $'($tag)^{commit}' | str trim

            let prepared = checked 'Read release commit' git rev-parse HEAD | str trim

            let parent = checked 'Read release parent' git rev-parse HEAD^ | str trim

            let files = checked 'Check release changes' git diff-tree --no-commit-id --name-only -r HEAD | lines

            if $tagged != $prepared or $parent != $source or $files != [provider/CHANGELOG.md] { fail 'Provider preparation must change only the changelog on the tested commit' }

            checked 'Push provider release commit and tag' git push --atomic origin HEAD:main $tag | print
            {skip: 'false', tag: $tag}
        }
    }

    $outputs | write-outputs
} catch {|err|
    fail $'Prepare automatic provider release: ($err.msg)'
}
