#!/usr/bin/env nu

use ../../../scripts/lib.nu IMAGES
use lib.nu [checked fail]

try {
    let source = $env.GITHUB_SHA? | default { checked 'Read the built image source' git rev-parse HEAD | str trim }

    let sha = $source | str substring 0..<7

    let current = open chart/Chart.yaml | get version

    let base = checked 'List release tags' git tag --sort=-v:refname
    | lines
    | where ($it | str starts-with helm-v)
    | get --optional 0
    | default HEAD~1

    let changed = checked 'Read release changes' git diff --name-only $base HEAD
    | lines
    | any {|file|
            (($file | str starts-with chart/) and not ($file | str starts-with chart/tests/)) or ($IMAGES | any {|image| $file =~ $image.change_pattern})
        }

    let tag = if $changed {
        checked 'Calculate chart version' cog bump --package helm-v --auto --dry-run
        | lines
        | where ($it | str starts-with helm-v)
        | get --optional 0
    } else { null }

    let outputs = {
        current: $current
        release: (($tag != null) | into string)
        skip: (($tag == null) | into string)
    }
    | merge (
        $IMAGES | reduce --fold {} {|image, result|
            $result | insert $image.id $'($image.tag_prefix)($sha)'
        }
    )
    | if $tag == null { } else {
        insert tag $tag | insert next ($tag | str replace helm-v '')
    }

    let destination = $env.CI_OUTPUT_FILE? | default ($env.GITHUB_OUTPUT?)

    $outputs
    | items {|name, value| $'($name)=($value)' }
    | append ''
    | str join (char nl)
    | if ($destination | is-empty) { print --no-newline } else { save --append $destination }
} catch {|err| fail $'Resolve chart release inputs and decide whether to release: ($err.msg)' }
