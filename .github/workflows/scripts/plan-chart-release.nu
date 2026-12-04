#!/usr/bin/env nu

# Resolve chart release inputs and decide whether to release.

use ../../../scripts/lib.nu IMAGES
use lib.nu [checked fail]

try {
    let repository = $env.CI_REPOSITORY? | default ($env.GITHUB_REPOSITORY?)

    if ($repository | is-empty) { fail 'The repository is required' }

    let owner = $repository | parse '{owner}/{repository}' | get 0.owner

    let registry = $env.CI_REGISTRY? | default ghcr.io

    let images = $IMAGES | each {|image|

        let name = $env | get --optional $'($image.id | str uppercase)_IMAGE' | default $image.name

        let address = $'($registry)/($owner)/($name)'

        let digest = checked 'Read latest image digest' crane digest $'($address):latest' | str trim

        let tag = checked 'List image tags' crane ls $address | lines | where $it =~ '^([0-9]+-)?[0-9a-f]{7}$' | par-each {|candidate|

            if ((checked 'Read image digest' crane digest $'($address):($candidate)') | str trim) == $digest { $candidate }
        } | compact | sort | get --optional 0

        let resolved = if ($tag | is-not-empty) and $tag != '{}' { $tag } else if ($image.fallback | is-not-empty) { $image.fallback } else {
            fail $'No image tag is available for ($name)'
        }
        {id: $image.id, tag: $resolved}
    }

    let current = open helm/Chart.yaml | get version

    let base = checked 'List release tags' git tag --sort=-v:refname | lines | where ($it | str starts-with helm-v) | get --optional 0 | default HEAD~1

    let files = checked 'Read release changes' git diff --name-only $base HEAD | lines

    let changed = $files | any {|file|
        (($file | str starts-with helm/) and not ($file | str starts-with helm/tests/)) or ($IMAGES | any {|image| $file =~ $image.change_pattern})
    }

    let commits = (checked
        'Read release history'
        git
        log
        --no-merges
        --format=%H
        $'($base)..HEAD'
    ) | lines

    let product = $commits | any {|sha|

        let subject = checked 'Read commit subject' git log --max-count 1 --format=%s $sha | str trim

        let paths = checked 'Read commit paths' git diff-tree --no-commit-id --name-only -r $sha | lines
        ($subject =~ '^(feat|fix)(\([^)]*\))?!?: ' or $subject =~ '^[a-z]+(\([^)]*\))?!: ') and ($paths | any {|file| $file !~ '^(provider/|docs/)'})
    }

    let tag = if $changed and $product {
        (checked
            'Calculate chart version'
            cog
            bump
            --package
            helm-v
            --auto
            --dry-run
        ) | lines | where $it =~ ^helm-v\d+\.\d+\.\d+ | get --optional 0
    } else { null }

    let planned = {
        current: $current
        release: (($tag != null) | into string)
        skip: (($tag == null or not $changed or not $product) | into string)
    }
    | merge (
        $images
        | reduce --fold {} {|image, result| $result | insert $image.id $image.tag }
    )

    let outputs = if $tag == null {
        $planned
    } else {
        $planned | insert tag $tag | insert next ($tag | str replace helm-v '')
    }

    let destination = $env.CI_OUTPUT_FILE? | default ($env.GITHUB_OUTPUT?)

    let lines = $outputs | items {|name, value| $'($name)=($value)' } | str join (char nl)

    if ($destination | is-empty) {
        print $lines
    } else {
        $lines + (char nl) | save --append $destination
    }
} catch {|err| fail $'Resolve chart release inputs and decide whether to release: ($err.msg)' }
