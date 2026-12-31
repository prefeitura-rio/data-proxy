#!/usr/bin/env nu

# Build the provider archives with Nix, sign their checksums and publish the GitHub release.

use lib.nu [checked fail sign-provider-checksums]

try {
    let tag = $env.PROVIDER_TAG
    let version = $tag | str replace --regex ^v ''

    for name in [
        TERRAFORM_REGISTRY_HOST
        TERRAFORM_REGISTRY_NAMESPACE
        TERRAFORM_REGISTRY_BUCKET
    ] {
        if $env not-has $name { fail $'Missing ($name)' }
    }

    let notes = $env.PWD | path join packaged provider-notes.md

    if not ($notes | path exists) { fail $'Missing release notes: ($notes)' }

    let output = with-env {PROVIDER_VERSION: $version} {
        checked 'Build provider release' devenv build outputs.provider | from json | get 'outputs.provider'
    }

    let manifest = $'data-proxy_($version)_SHA256SUMS'

    let files = [linux_amd64 linux_arm64 darwin_amd64 darwin_arm64 windows_amd64]
    | each {|platform| $'data-proxy_($version)_($platform).zip' }
    | append $manifest

    for name in $files {
        if not ($output | path join $name | path exists) { fail $'Missing provider artifact: ($name)' }
    }

    let destination = $env.PWD | path join packaged provider

    mkdir $destination

    for name in $files {
        cp ($output | path join $name) ($destination | path join $name)
    }

    let checksums = $destination | path join $manifest

    sign-provider-checksums $checksums

    let signature = $'($checksums).sig'

    if not ($signature | path exists) { fail $'Missing checksum signature: ($signature)' }

    let assets = $files | each {|name| $destination | path join $name } | append $signature

    checked 'Publish provider release' gh release create $tag --verify-tag --title $tag --notes-file $notes ...$assets | print
} catch {|err| fail $'Build, sign and publish the provider release: ($err.msg)' }
