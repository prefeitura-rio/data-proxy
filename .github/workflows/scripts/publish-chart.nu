#!/usr/bin/env nu

# Push the packaged chart to the OCI registry and extract the committed release notes.

use lib.nu [checked fail registry-context release-notes]

try {
    let context = registry-context

    let tag = $env.RELEASE_TAG

    $context.token
    | checked 'Authenticate chart registry' helm registry login $context.registry --username $context.user --password-stdin
    | ignore

    checked 'Publish chart' helm push (glob packaged/*.tgz | first) $'oci://($context.registry)/($context.owner)/charts' | ignore

    release-notes CHANGELOG.md $tag packaged/notes.md
} catch {|err|
    fail $'Publish the packaged chart and extract committed release notes: ($err.msg)'
}
