#!/usr/bin/env nu

use lib.nu [checked fail]

# Read a stable provider version, or return null for an unrelated or invalid tag.
# nu-lint-ignore: missing_output_type
export def provider-version [tag: string]: any -> any {
    try {
        $tag
        | parse '{prefix}v{version}'
        | where prefix in ['' terraform-]
        | get 0.version
        | into semver
        | if $in.pre == '' and $in.build == '' { $in } else { null }
    } catch { null }
}

# Require registry settings and a stable version above all published provider versions.
export def validate-version [tag: string]: nothing -> nothing {
    let version = provider-version $tag

    if ($version | is-empty) or not ($tag | str starts-with v) { fail 'Provider publication requires a stable vX.Y.Z tag' }

    [
        TERRAFORM_REGISTRY_HOST
        TERRAFORM_REGISTRY_NAMESPACE
        TERRAFORM_REGISTRY_BUCKET
    ]
    # nu-lint-ignore: unsafe_dynamic_record_access
    | where ($env not-has $it or ($env | get $it | is-empty))
    | get --optional 0
    | if ($in | is-not-empty) { fail $'Missing ($in)' }

    let releases = try {
        checked 'Read published provider releases' gh api --paginate --slurp $'repos/($env.GITHUB_REPOSITORY)/releases'
        | from json
        | flatten
        | where not $it.draft and not $it.prerelease
        | each {|release|
            let version = provider-version $release.tag_name

            if ($version | is-not-empty) { $release | insert version $version }
        }
        | compact
    } catch {|err|
        fail $'Read published provider versions for ($env.GITHUB_REPOSITORY): ($err.msg)'
    }

    if ($releases | group-by version | values | any {|group| ($group | length) > 1 }) { fail 'Multiple provider releases contain the same semantic version' }

    if ($releases | any {|release| $version <= $release.version }) {
        fail 'The provider version must exceed every published provider version'
    }
}

def main [] {
    try {
        let tag = $env.PROVIDER_TAG

        if (provider-version $tag | is-empty) or not ($tag | str starts-with v) { fail 'Provider publication requires a stable vX.Y.Z tag' }

        checked 'Require reviewed provider history' git merge-base --is-ancestor $tag refs/remotes/origin/main | ignore

        let head = checked 'Read checked commit' git rev-parse HEAD | str trim

        let tagged = checked 'Read tagged commit' git rev-parse $'($tag)^{commit}' | str trim

        if $head != $tagged { fail 'The provider tag must select the checked commit' }

        validate-version $tag
    } catch {|err| fail $'Validate reviewed provider history and increasing release versions: ($err.msg)' }
}
