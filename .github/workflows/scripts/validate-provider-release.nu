#!/usr/bin/env nu

# Check that PROVIDER_TAG is a stable vX.Y.Z tag above every published provider version.
# Set PROVIDER_CHECK_HISTORY=true to also require that main reviewed the tag and that HEAD is the tagged commit.

use lib.nu [checked fail provider-version published-provider-releases]

try {
    let tag = $env.PROVIDER_TAG

    let version = provider-version $tag

    if ($version | is-empty) or not ($tag | str starts-with v) { fail 'Provider publication requires a stable vX.Y.Z tag' }

    if ($env.PROVIDER_CHECK_HISTORY? | default false | into bool) {
        checked 'Require reviewed provider history' git merge-base --is-ancestor $tag refs/remotes/origin/main | ignore

        let head = checked 'Read checked commit' git rev-parse HEAD | str trim

        let tagged = checked 'Read tagged commit' git rev-parse $'($tag)^{commit}' | str trim

        if $head != $tagged { fail 'The provider tag must select the checked commit' }
    }

    let missing = [
        TERRAFORM_REGISTRY_HOST
        TERRAFORM_REGISTRY_NAMESPACE
        TERRAFORM_REGISTRY_BUCKET
    ]
    | where ($env not-has $it or ($env not-has $it))

    if ($missing | is-not-empty) { fail $'Missing ($missing | first)' }

    if (published-provider-releases | any {|release| $version <= $release.version }) {
        fail 'The provider version must exceed every published provider version'
    }
} catch {|err| fail $'Validate reviewed provider history and increasing release versions: ($err.msg)' }
