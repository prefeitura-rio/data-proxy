use lib.nu [checked fail]

const CRD_SCHEMA = 'https://raw.githubusercontent.com/datreeio/CRDs-catalog/main/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json'

# Run the chart unit tests, then validate rendered manifests with kubeconform.
def main []: nothing -> nothing {
    checked 'Chart unit tests' helm unittest chart/ | print

    let swagger = checked 'Swagger UI template' helm template data-proxy chart/ -f chart/ci/test-values.yaml --set swaggerUi.enabled=true --show-only templates/configmap-swagger-ui.yaml
        | from yaml
        | first
        | get data."initializer.js"
    $swagger | checked 'Swagger UI script tests' node chart/tests/swagger_ui.test.mjs | print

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
    | kubeconform -strict -summary -ignore-missing-schemas -schema-location default -schema-location $CRD_SCHEMA
}
