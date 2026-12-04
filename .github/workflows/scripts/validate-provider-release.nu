#!/usr/bin/env nu

# Validate reviewed provider history and increasing release versions.

use lib.nu [checked fail]

try {
    let tag = $env.PROVIDER_TAG

    let version = $tag | parse --regex '^v(?<version>(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*))$' | get --optional 0.version

    if $version == null { fail 'Provider publication requires a stable vX.Y.Z tag' }
    (checked
        'Require reviewed provider history'
        git
        merge-base
        --is-ancestor
        $tag
        refs/remotes/origin/main
    ) | ignore

    let head = checked 'Read checked commit' git rev-parse HEAD | str trim

    let tagged = checked 'Read tagged commit' git rev-parse $'($tag)^{commit}' | str trim

    if $head != $tagged { fail 'The provider tag must select the checked commit' }

    for name in [
        TERRAFORM_REGISTRY_HOST
        TERRAFORM_REGISTRY_NAMESPACE
        TERRAFORM_REGISTRY_BUCKET
    ] {
        let value = $env | get --optional $name

        if ($value | is-empty) { fail $'Missing ($name)' }
    }

    let repository = $env.GITHUB_REPOSITORY

    let releases = (checked
        'Read published provider releases'
        gh
        api
        --paginate
        --slurp
        $'repos/($repository)/releases'
    ) | from json | flatten | each {|release|

        let version = $release.tag_name | parse --regex '^(?:terraform-)?v(?<version>(?:0|[1-9]\d*)\.(?:0|[1-9]\d*)\.(?:0|[1-9]\d*))$' | get --optional 0.version

        if $version != null and not $release.draft and not $release.prerelease { $release | insert version $version }
    } | compact

    if ($releases | group-by version | values | any {|group| ($group | length) > 1 }) { fail 'Multiple provider releases contain the same semantic version' }

    let versions = $releases | get version

    if ($versions | is-not-empty) and ($version in $versions or (($versions | append $version | sort --natural | last) != $version)) {
        fail 'The provider version must exceed every published provider version'
    }
} catch {|err|
    fail $'Validate reviewed provider history and increasing release versions: ($err.msg)'
}
