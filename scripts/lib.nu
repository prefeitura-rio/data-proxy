use std/log

export const IMAGE_REGISTRY = 'registry.localhost:5001'
export const IMAGE_TAG_FILE = 'k3d/.tmp/tag'
export const CLUSTER_NAME = 'data-proxy'
export const PROFILE = 'k3d-data-proxy'
export const NAMESPACE = 'data-proxy'

# Project images shared by CI and local builds.
export const IMAGES = [
    {
        id: sync
        label: Sync
        name: data-proxy-sync
        containerfile: Containerfile.sync
        tag_prefix: ''
        local_tag_prefix: ''
        change_pattern: '^Containerfile\.sync$|^sync/(src/|pyproject\.toml$|uv\.lock$)|^migrations/'
        values_pattern: '^  image: .*data-proxy-sync:'
        sha_env: SYNC_SHA
        fallback: latest
    }
    {
        id: proxy
        label: Proxy
        name: data-proxy-proxy
        containerfile: null
        tag_prefix: ''
        local_tag_prefix: ''
        change_pattern: '^proxy/(src/|package\.nix$|devenv\.nix$)|^nix/lib/|^devenv\.lock$'
        values_pattern: '^  image: .*data-proxy-proxy:'
        sha_env: PROXY_SHA
        fallback: latest
    }
    {
        id: jobs
        label: Jobs
        name: data-proxy-jobs
        containerfile: null
        tag_prefix: ''
        local_tag_prefix: ''
        change_pattern: '^chart/(devenv|package)\.nix$|^nix/lib/'
        values_pattern: '^\s+image: .*data-proxy-jobs:'
        sha_env: NU_SHA
        fallback: latest
    }
    {
        id: postgres
        label: PostgreSQL
        name: data-proxy-postgres
        containerfile: null
        tag_prefix: 18-
        local_tag_prefix: 18.0.0-
        change_pattern: '^nix/(lib/|plugins\.nix)|^devenv\.lock$|^plugin/(pg_duckdb/|Makefile$|package\.nix$|[^/]+\.(control|sql)$|src/|include/|extensions/)'
        values_pattern: '^  image: .*data-proxy-postgres:'
        sha_env: PG_SHA
        fallback: ''
    }
    {
        id: duckdb
        label: 'DuckDB plugin'
        name: data-proxy-duckdb
        containerfile: null
        tag_prefix: ''
        local_tag_prefix: ''
        change_pattern: '^nix/plugins\.nix$|^plugin/(include/|extensions/duckdb/)'
        values_pattern: '^\s+image: .*data-proxy-duckdb:'
        sha_env: DUCKDB_SHA
        fallback: ''
    }
    {
        id: console
        label: Console
        name: data-proxy-console
        containerfile: null
        tag_prefix: ''
        local_tag_prefix: ''
        change_pattern: '^console/(ui/|notebooks/|package\.nix$|devenv\.nix$)|^nix/lib/|^devenv\.(lock|yaml)$'
        values_pattern: '^  image: .*data-proxy-console:'
        sha_env: CONSOLE_SHA
        fallback: latest
    }
]

# Log an error and stop the script with contextual failure details.
@example "Stop with an error" { fail 'Example failure' }
export def fail [message: string]: nothing -> error {
    log error $message

    error make {
        msg: $message
        labels: [
            {
                text: 'raised here'
                span: (metadata $message).span
            }
        ]
    }
}

# Read UTF-8 text and identify the file when it fails.
export def read-text [file: path]: nothing -> string {
    try {
        open --raw $file | decode utf-8
    } catch {|err|
        fail $'Cannot read ($file): ($err.msg)'
    }
}

# Read a configuration record using the format of the file extension.
export def read-data [file: path]: nothing -> record {
    try {
        let data: record = open $file
        return $data
    } catch {|err| fail $'Cannot read ($file): ($err.msg)' }
}

# Write text without hiding filesystem failures.
export def write-text [file: path, --append, --force]: string -> nothing {
    let text = $in
    try {
        if $append {
            $text | save --append $file
        } else if $force {
            $text | save --force $file
        } else {
            $text | save $file
        }
    } catch {|err| fail $'Cannot write ($file): ($err.msg)' }
}

# Create directories and identify failures before dependent operations run.
export def make-dirs [...paths: path]: nothing -> nothing {
    try { mkdir ...$paths } catch {|err| fail $'Cannot create directories ($paths | str join ", "): ($err.msg)' }
}

# Return the output of a finished command, or fail with its error text.
@example "Read successful command output" { {stdout: ready, stderr: '', exit_code: 0} | check-result probe } --result ready
export def check-result [what: string]: record<stdout: string, stderr: string, exit_code: int> -> string {
    let result = $in

    if $result.exit_code != 0 {
        fail $'($what) failed: ($result.stderr | str trim)'
    }

    $result.stdout
}

# Run an external command with the input of the pipeline, and return its output or fail with its error text and name.
@example "Capture command output" { checked 'Nushell version' nu --version }
export def --wrapped checked [what: string, ...command: string]: nothing -> string, string -> string {
    let input = $in
    let arguments = $command | skip 1

    $input | ^($command | first) ...$arguments | complete | check-result $what
}

# Poll a readiness check until it returns true or attempts are exhausted.
@example "Check immediate readiness" { poll {|| true } {interval: 1ms, max_attempts: 1} } --result true
export def poll [check: closure, config: record<interval: duration, max_attempts: int>]: nothing -> bool {
    mut attempts = $config.max_attempts

    while $attempts > 0 {
        if (do $check) { return true }
        sleep $config.interval
        $attempts -= 1
    }

    false
}

# The images that Nix builds: every directory of plugin/extensions, and the postgres, jobs, proxy and console images.
def nix-images []: nothing -> list<record<profile: string, output: string, name: string, prefix: string>> {
    let extensions = glob --no-file plugin/extensions/* | path basename
    let plugins = $extensions | each {|plugin| {profile: plugin output: $'images.pg_data_proxy_($plugin)' name: $'data-proxy-($plugin)' prefix: ''} }

    $plugins | append [
        {profile: plugin output: images.postgres name: data-proxy-postgres prefix: 18.0.0-}
        {profile: chart output: images.jobs name: data-proxy-jobs prefix: ''}
        {profile: proxy output: images.proxy name: data-proxy-proxy prefix: ''}
        {profile: console output: images.console name: data-proxy-console prefix: ''}
    ]
}

# Build the image outputs of one profile and return their OCI layout paths by output name.
def build-outputs [profile: string, ...outputs: string]: nothing -> table<key: string, path: string> {
    try {
        (checked
            $'Build the ($profile) images'
            devenv
            --profile
            $profile
            build
            ...($outputs | each {|output| $'outputs.($output)' })
        )
        | from json
        | transpose key path
    } catch {|err|
        fail $'Could not build the ($profile) images: ($err.msg)'
    }
}

# Push one built OCI layout to the local registry.
def push-layout [outputs: table<key: string, path: string>, output: string, reference: string]: nothing -> nothing {
    let layout = $outputs | where key == $'outputs.($output)' | get --optional 0.path

    if $layout == null { fail $'The build returned no path for ($output)' }

    log info $'Pushing ($reference)...'
    checked $'Push ($reference)' crane push --insecure $layout $reference | ignore
}

# Build and publish configured images using existing files from the working tree.
@example "Build and publish an image" { [
    {
    image: 'localhost:5000/data-proxy-sync:example'
    containerfile: Containerfile.sync
}
] | build-images }
export def build-images []: list<record> -> nothing {
    let images = $in
    let context = $"/tmp/data-proxy-build-(random uuid)"

    try {
        mkdir $context

        for file in (
            git ls-files --cached --others --exclude-standard
            | lines
            | where ($it | path exists)
        ) {
            let destination = $context | path join $file
            mkdir ($destination | path dirname)
            cp $file $destination
        }

        for image in $images {
            log info $'Building ($image.image)...'
            podman build --format docker --ignorefile ($context | path join .dockerignore) --tag $image.image --file $image.containerfile ...($image.arguments? | default []) $context

            log info $'Pushing ($image.image)...'
            podman push --tls-verify=false $image.image
        }
    } catch {|err|
        fail $'Could not build local images: ($err.msg)'
    } finally {
        rm --recursive --force $context
    }
}

# Return the repository git root.
@example "Locate the checkout" { git-root }
export def git-root []: nothing -> string {
    git rev-parse --show-toplevel | str trim
}

# Return the local k3d kubeconfig path.
@example "Locate the cluster kubeconfig" { local-kubeconfig }
export def local-kubeconfig []: nothing -> string {
    git-root | path join k3d .kubeconfig
}

# Read the immutable local image tag from the latest build.
@example "Read the latest local build tag" { local-image-tag }
export def local-image-tag []: nothing -> string {
    let tag_file = git-root | path join $IMAGE_TAG_FILE

    read-text $tag_file | str trim
}

# Return local registry images for one immutable tag.
def local-images [tag: string]: nothing -> list<record> {
    $IMAGES | where containerfile != null | each {|image|
        {
            image: $'($IMAGE_REGISTRY)/($image.name):($image.local_tag_prefix)($tag)'
            containerfile: $image.containerfile
        }
    }
}

# Build the Nix images and push them to the local registry with one tag.
@example "Publish the Nix images" { push-nix-images local-20260101000000 }
export def push-nix-images [tag: string]: nothing -> nothing {
    let images = nix-images

    for profile in ($images | get profile | uniq) {
        let selected = $images | where profile == $profile
        let outputs = build-outputs $profile ...($selected | get output)

        for image in $selected {
            (push-layout
                $outputs
                $image.output
                $'($IMAGE_REGISTRY)/($image.name):($image.prefix)($tag)'
            )
        }
    }
}

# Build and publish the k6 image with its own tag and return the tag.
@example "Build and publish a k6 image" { build-k6-image }
export def build-k6-image []: nothing -> string {
    let tag = $"k6-(date now | format date %Y%m%d%H%M%S)"
    let outputs = build-outputs default images.k6

    push-layout $outputs images.k6 $'($IMAGE_REGISTRY)/k6:($tag)'

    $tag
}

# Build and push local images with one immutable tag.
@example "Build and publish local images" { build-local-images }
export def build-local-images []: nothing -> string {
    let tag = $"local-(date now | format date %Y%m%d%H%M%S)"
    let tag_file = git-root | path join $IMAGE_TAG_FILE

    log info $"Building local images with tag ($tag)..."
    push-nix-images $tag
    local-images $tag | build-images

    $tag | write-text $tag_file --force

    $tag
}

# Check the host BigQuery emulator and its dummy credentials, start the relay for the cluster, and return the relay address.
export def bigquery-endpoint []: nothing -> record<address: string, port: int> {
    let endpoint = $env.BIGQUERY_EMULATOR_HOST?
    let ca = $env.REQUESTS_CA_BUNDLE?
    let credentials = $env.GOOGLE_APPLICATION_CREDENTIALS?
    if ($endpoint | is-empty) or ($ca | is-empty) or ($credentials | is-empty) {
        fail 'Start the host emulator first: devenv up bigquery'
    }
    let probe = curl --fail --silent --show-error --max-time 5 --cacert $ca $'($endpoint)/bigquery/v2/projects/test/datasets' | complete
    if $probe.exit_code != 0 { fail 'The host emulator is unavailable. Run: devenv up bigquery' }
    let adc = read-data $credentials
    if $adc.type? != authorized_user or $adc.client_id? != emulator or $adc.refresh_token? != emulator {
        fail 'Local tests require the dummy credentials from devenv up bigquery'
    }
    let port = $env.BIGQUERY_EMULATOR_PORT | into int
    let target = $'TCP:host.containers.internal:($port)'
    let name = 'data-proxy-bigquery'
    if (podman container exists $name | complete).exit_code == 0 {
        let current = try {
            podman inspect $name | from json | first
        } catch {
            fail 'Could not inspect the emulator relay'
        }
        if not $current.State.Running or ($current.Config.Cmd | last) != $target {
            (checked
                'Replace the emulator relay'
                podman
                rm
                --force
                --volumes
                $name
            ) | ignore
        }
    }
    if (podman container exists $name | complete).exit_code != 0 {
        let binary = which socat | first | get path
        let package = $binary | path dirname | path dirname
        let image = read-data (git-root | path join k3d k3d.yaml) | get image
        (checked
            'Start the external emulator relay'
            podman
            run
            --detach
            --name
            $name
            --network
            $CLUSTER_NAME
            --read-only
            --image-volume=ignore
            --cap-drop
            all
            --security-opt
            no-new-privileges
            --user
            65534
            --volume
            $'($package):/relay:ro'
            --entrypoint
            /relay/bin/socat
            $image
            $'TCP-LISTEN:($port),fork,reuseaddr'
            $target
        ) | ignore
    }
    let relay = try {
        podman inspect $name | from json | first
    } catch {
        fail 'Could not inspect the emulator relay'
    }
    let address = $relay.NetworkSettings.Networks | get --optional $CLUSTER_NAME | get IPAddress
    if not $relay.State.Running or ($address | is-empty) { fail 'The external emulator relay did not start' }
    {address: $address, port: $port}
}

# Run kubectl against the local k3d context.
@example "List local sync pods" { wrap-kubectl '.kube/config' -n data-proxy get pods }
export def --wrapped wrap-kubectl [kubecfg: path, ...rest: string]: string -> string, nothing -> string {
    let input = $in
    with-env {KUBECONFIG: $kubecfg} {
        $input | checked kubectl kubectl --context $PROFILE ...$rest
    }
}

# Run Helmfile against the local k3d kubeconfig and optional image tag.
@example "Preview the local deployment" { wrap-helmfile '.kube/config' diff }
export def --wrapped wrap-helmfile [kubecfg: path, --image-tag: string, ...rest: string]: nothing -> string, nothing -> nothing {
    let emulator = bigquery-endpoint
    let helm_env = {
        KUBECONFIG: $kubecfg
        BIGQUERY_EMULATOR_ADDRESS: $emulator.address
        BIGQUERY_EMULATOR_PORT: ($emulator.port | into string)
    }
    | if $image_tag == null { } else { upsert LOCAL_IMAGE_TAG $image_tag }

    with-env $helm_env {
        let file = git-root | path join k3d helmfile.yaml.gotmpl
        if 'sync' in $rest {
            let current = wrap-kubectl $kubecfg -n kube-system get configmap coredns-custom --ignore-not-found -o json
            if ($current | str trim | is-empty) {
                checked helmfile helmfile --file $file --selector name=manifests sync | print
                wrap-kubectl $kubecfg -n kube-system rollout restart deployment/coredns | print
                wrap-kubectl $kubecfg -n kube-system rollout status deployment/coredns --timeout=2m | print
            }
        }
        checked helmfile helmfile --file $file ...$rest
    }
}

# Wait for every listed rollout reference to become ready.
@example "Wait for a sync rollout" { [data-proxy/data-proxy-sync] | wait-for deployment '.kube/config' }
export def wait-for [kind: string, kubecfg: path]: list<string> -> nothing {
    for ref in $in {
        let target = $ref | parse '{namespace}/{name}' | first

        log info $'  ($kind)/($target.namespace)/($target.name)...'
        (wrap-kubectl
            $kubecfg
            -n
            $target.namespace
            rollout
            status
            $'($kind)/($target.name)'
            --timeout=15m
        )
    }
}

# Render one SQL template with minijinja-cli and a JSON context, and return the SQL.
@example "Render a test SQL template" { render-template 'sync/tests/templates/postgres/create_ducklake_catalog_secret.sql' {
    catalog_host: localhost
    catalog_port: 5432
    catalog_database: ducklake
    catalog_user: test
    catalog_password: test
} }
export def render-template [template: path, context: record = {}]: nothing -> string {
    $context
    | to json
    | minijinja-cli --strict --autoescape none --format json $template -
    | complete
    | check-result $'Rendering of ($template)'
}

# Return the address of one database of the PostgreSQL test server.
@example "Construct a test connection URL" { test-url test '5432' } --result postgresql://test:test@127.0.0.1:5432/test
export def test-url [database: string, port: string]: nothing -> string {
    $'postgresql://test:test@127.0.0.1:($port)/($database)'
}

# Run one SQL script on the database at the address, and stop at the first error.
@example "Probe an example database" { 'SELECT 1;' | run-sql postgresql://localhost/example }
export def run-sql [url: string]: string -> nothing {
    psql $url --no-psqlrc --quiet --set=ON_ERROR_STOP=1
    | complete
    | check-result $'psql on ($url)'
    | ignore
}

# Default chart roles for migration grants in tests.
export const MIGRATION_ROLES = {
    AUTH_ANON_ROLE: anon
    AUTH_SERVING_ROLE: serving
    AUTH_USER_ROLE: dp_api
    AUTH_SIGNER_ROLE: migration_signer
    PGUSER: test
}

# Create the logins and the request roles that the production migrations expect, unless they exist.
@example "Create the roles of a test server" { create-roles postgresql://test:test@127.0.0.1:5432/postgres }
export def create-roles [url: string]: nothing -> nothing {
    let rules = open (git-root | path join migrations rbac.json)
    let create = {|name: string, options: string|
        "DO $$ BEGIN IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = '" + $name + "') THEN CREATE ROLE \"" + $name + "\" " + $options + "; END IF; END $$;"
    }

    [
        ...([serving migration_signer] | each {|name| do $create $name "LOGIN NOINHERIT PASSWORD 'test'" })
        ...($rules.roles | get name | prepend [duckdb user anon] | each {|name| do $create $name NOLOGIN })
    ]
    | str join (char nl)
    | run-sql $url
}

# Apply migrations to a database, optionally stopping at --to.
@example "Apply application migrations" { goose-up console postgresql://localhost/example }
export def goose-up [
    folder: path
    url: string
    --to: int
    --roles: record = {}
]: nothing -> nothing {
    let dir = git-root | path join migrations $folder
    let command = if $to == null {
        [up]
    } else {
        [
            up-to
            ($to | into string)
        ]
    }

    let rules = try {
        open --raw (git-root | path join migrations rbac.json) | encode base64
    } catch {|err|
        fail $'Cannot read migrations/rbac.json: ($err.msg)'
    }

    with-env ($MIGRATION_ROLES | merge $roles | merge {RBAC_RULES: $rules}) {
        goose -dir $dir postgres $url ...$command
    }
    | complete
    | check-result $'goose ($command | str join " ") of ($folder)'
    | ignore
}

# Create the DBOS tables of the database at the address, which the console views read.
@example "Apply DBOS migrations" { dbos-migrate postgresql://localhost/example }
export def dbos-migrate [url: string]: nothing -> nothing {
    uv run --frozen --project (git-root | path join sync) dbos migrate --sys-db-url $url --schema dbos
    | complete
    | check-result $'dbos migrate on ($url)'
    | ignore
}
