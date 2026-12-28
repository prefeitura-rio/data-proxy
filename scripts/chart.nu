use lib.nu [checked fail]

# Show the chart commands.
def main []: nothing -> nothing {
    help main
}

# Package the chart as a Helm OCI artifact and retain the archive for the GitHub release.
def "main package" [
    chart: path # Chart source directory that contains Chart.yaml.
    output: path # Destination directory for the OCI layout and chart archive.
]: nothing -> nothing {
    try {
        let chart = $chart | path expand
        let output = $output | path expand
        let metadata = open ($chart | path join Chart.yaml)
        let tag = $metadata.version | into string | str replace --all + _
        let filename = $'($metadata.name)-($metadata.version).tgz'
        let config = $env.TMPDIR | path join config.json
        let created = $env.SOURCE_DATE_EPOCH | into int | $in * 1_000_000_000 | into datetime | format date %Y-%m-%dT%H:%M:%SZ

        $env.HOME = $env.TMPDIR
        $metadata | to json | save $config
        checked 'Package the chart' helm package $chart --destination $output | ignore

        cd $output
        (
            checked 'Build the chart OCI artifact' oras push
                --oci-layout $'($output):($tag)'
                --image-spec v1.0
                --annotation $'org.opencontainers.image.created=($created)'
                --config $'($config):application/vnd.cncf.helm.config.v1+json'
                $'($filename):application/vnd.cncf.helm.chart.content.v1.tar+gzip'
        ) | ignore
    } catch {|err|
        fail $'Package the chart as an OCI artifact: ($err.msg)'
    }
}

# Run the chart unit tests, then validate rendered manifests with kubeconform.
def "main test" []: nothing -> nothing {
    for case in (open chart/tests/invalid-values.json) {
        let file = mktemp --suffix=.yaml | str trim

        try {
            $case.values | to yaml | save --force $file
            let result = helm template data-proxy chart/ -f chart/ci/test-values.yaml -f $file | complete

            if $result.exit_code == 0 or not ($result.stderr | str contains $case.error) {
                fail $'Invalid chart values did not fail as expected: ($case.name): ($result.stderr)'
            }
        } catch {|err|
            rm --force $file
            fail $err.msg
        }
        rm --force $file
    }

    checked 'Chart unit tests' helm unittest chart/ | print

    let kubernetes = $env.KUBERNETES_SCHEMAS | path join '{{.NormalizedKubernetesVersion}}-standalone{{.StrictSuffix}}' '{{.ResourceKind}}{{.KindSuffix}}.json'
    let crds = $env.CRD_SCHEMAS | path join '{{.Group}}' '{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'

    let rendered = checked 'Chart templates' helm template data-proxy chart/ -f chart/ci/test-values.yaml
    try {
        $rendered | from yaml
    } catch {|err|
        fail $'Cannot parse rendered Helm manifests: ($err.msg)'
    }
    | compact
    | each {|doc|
        match $doc.kind {
            "Cluster" => ($doc | upsert spec.instances 1)
            _ => $doc
        }
        | to json --raw
    }
    | str join "\n---\n"
    | kubeconform -strict -summary -ignore-missing-schemas -schema-location $kubernetes -schema-location $crds
}
