#!/usr/bin/env nu

# Validate provider artifacts and publish static registry documents.

use lib.nu [checked fail]

try {
    let fingerprint = $env.GPG_FINGERPRINT

    let armor = (checked
        'Export public provider key'
        gpg
        --batch
        --armor
        --export
        $fingerprint
    )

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

    let namespace = $env.TERRAFORM_REGISTRY_NAMESPACE

    let bucket = $env.TERRAFORM_REGISTRY_BUCKET

    if ($namespace | is-empty) or ($bucket | is-empty) { fail 'Registry namespace and bucket are required' }

    let root = $'v1/providers/($namespace)/data-proxy'

    let documents = [
        {
            path: .well-known/terraform.json
            body: {providers.v1: /v1/providers/}
        }
    ]

    mut versions = []

    mut downloads = []

    for release in $releases {
        let assets = $release.assets | get name

        let checksums = $assets | where $it =~ '(^|_)(SHA256SUMS|checksums\.txt)$'

        if ($checksums | length) != 1 { fail 'The provider release must contain one checksum manifest' }

        let checksum = $checksums | first

        if $'($checksum).sig' not-in $assets { fail $'The checksum signature is missing for ($release.tag_name)' }

        let sums = (checked
            'Read published checksums'
            gh
            release
            download
            $release.tag_name
            --pattern
            $checksum
            --output
            -
        )
        | parse --regex '(?m)^(?<hash>[0-9a-f]+)\s+\*?(?<name>\S+)$'
        | reduce --fold {} {|row, result| $result | insert $row.name $row.hash }

        let archives = $sums | transpose filename sha256 | where filename =~ \.zip$ | each {|archive|

            let platform = $archive.filename | parse --regex '_(?<os>[a-z]+)_(?<arch>[a-z0-9]+)\.zip$' | get --optional 0

            if $platform == null or $archive.filename not-in $assets or $archive.sha256 !~ '^[0-9a-f]{64}$' { fail $'Invalid or missing archive: ($archive.filename)' }

            $archive | merge $platform
        }

        if ($archives | is-empty) or (($archives | uniq-by os arch | length) != ($archives | length)) { fail 'Missing or duplicate provider platforms' }

        if ($assets | where $it =~ \.zip$ | length) != ($archives | length) { fail 'The checksum manifest omits provider archives' }

        $versions ++= [
            {
                version: $release.version
                protocols: ['6.0']
                platforms: ($archives | select os arch)
            }
        ]

        let base = $'($env.GITHUB_SERVER_URL)/($repository)/releases/download/($release.tag_name)'

        for archive in $archives {
            $downloads ++= [
                {
                    path: $'($root)/($release.version)/download/($archive.os)/($archive.arch)'
                    body: {
                        protocols: ['6.0']
                        os: $archive.os
                        arch: $archive.arch
                        filename: $archive.filename
                        download_url: $'($base)/($archive.filename)'
                        shasums_url: $'($base)/($checksum)'
                        shasums_signature_url: $'($base)/($checksum).sig'
                        shasum: $archive.sha256
                        signing_keys: {
                            gpg_public_keys: [
                                {
                                    key_id: ($fingerprint | str substring (-16)..)
                                    ascii_armor: $armor
                                }
                            ]
                        }
                    }
                }
            ]
        }
    }

    let output = $env.PWD | path join packaged registry

    for document in [
        ...$documents
        {
            path: $'($root)/versions'
            body: {versions: $versions}
        }
        ...$downloads
    ] {
        let file = $output | path join $document.path

        mkdir ($file | path dirname)

        $document.body | to json | save --force $file
    }

    let sources = [.well-known v1] | each {|name| $output | path join $name }

    (checked
        'Publish registry documents'
        gcloud
        storage
        cp
        --recursive
        --content-type=application/json
        --cache-control=public,max-age=60
        ...$sources
        $'gs://($bucket)/'
    ) | print
} catch {|err| fail $'Validate provider artifacts and publish static registry documents: ($err.msg)' }
