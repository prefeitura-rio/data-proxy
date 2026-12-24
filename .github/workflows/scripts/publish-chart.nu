#!/usr/bin/env nu

# Copy the chart OCI artifact to the registry and extract the committed release notes.

use lib.nu [checked fail registry-context release-notes]

try {
    let context = registry-context

    let tag = $env.RELEASE_TAG

    let chart = open chart/Chart.yaml
    let version = $chart.version | into string | str replace --all '+' '_'

    $context.token
    | checked 'Authenticate chart registry' oras login $context.registry --username $context.user --password-stdin
    | ignore

    checked 'Publish chart' oras copy --from-oci-layout $'packaged/chart:($version)' $'($context.registry)/($context.owner)/charts/($chart.name):($version)' | ignore

    release-notes CHANGELOG.md $tag packaged/notes.md
} catch {|err|
    fail $'Publish the packaged chart and extract committed release notes: ($err.msg)'
}
