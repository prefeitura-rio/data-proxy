use std/log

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

# Return the output of a finished command, or fail with its error text.
@example "Read successful command output" { {stdout: ready, stderr: '', exit_code: 0} | check-result probe } --result ready
export def check-result [what: string]: record<stdout: string, stderr: string, exit_code: int> -> string {
    let result = $in

    if $result.exit_code != 0 {
        fail $'($what) failed: ($result.stderr | str trim)'
    }

    $result.stdout | str trim
}

# Run a check until it returns true, and fail when the timeout ends first.
@example "Wait for a ready check" { wait-until readiness {|| true } }
export def wait-until [
    description: string
    check: closure
    --timeout: duration = 10min
    --interval: duration = 2sec
]: nothing -> nothing {
    let deadline = (date now) + $timeout

    loop {
        if (do $check) {
            log info $'Done waiting for ($description)'
            return
        }

        if (date now) >= $deadline {
            fail $'Timed out after ($timeout) waiting for ($description)'
        }

        log info $'Waiting for ($description)'
        sleep $interval
    }
}

# Return the list of schemas to process, filtered by SCHEMA env var when set.
@example "Read configured schemas" { with-env {SCHEMA: ''} { {
    schemas: {alpha: {}, beta: {}}
} | schema-list } } --result [alpha beta]
export def schema-list []: record -> list<string> {
    let all = $in.schemas | columns
    let target = $env.SCHEMA?

    if $target == null or ($target | is-empty) {
        return $all
    }

    $all | where $it == $target
}

# Run one read query on the database and return the rows as text, one line for each row and a comma between the columns.
@example "Read configured schema names" { query-sql 'SELECT name FROM config.schemas' }
export def query-sql [query: string]: nothing -> string {
    psql $env.PG_DATABASE_URL --no-psqlrc --quiet -t -A -F ',' -c $query | complete | check-result 'SQL query'
}

# Read the synchronization configuration from the console tables or fail with contextual logging.
@example "Read configured schema names" { sync-config | get schemas | columns }
export def sync-config []: nothing -> record {
    let document = try {
        query-sql 'SELECT config.current()' | from json
    } catch {|err|
        fail $'The configuration is not JSON: ($err.msg)'
    }

    let schemas = $document.projects | transpose project body | each {|project|
        $project.body.schemas | items {|name, body|
            {name: $'($project.project)__($name)', body: $body}
        }
    } | flatten | reduce --fold {} {|schema, result|
        $result | insert $schema.name $schema.body
    }

    {schemas: $schemas}
}

# Wait until the configured SQL probe succeeds or reaches its timeout.
@example "Wait for database roles" { wait-for-sql 'request roles' "SELECT EXISTS (SELECT FROM pg_roles WHERE rolname = 'anon')" }
export def wait-for-sql [
    description: string
    probe: string
    --dsn: string
    --timeout: duration = 10min
    --interval: duration = 2sec
]: nothing -> nothing {
    let args = [
        ...(if $dsn == null { [] } else { [$dsn] })
        --no-psqlrc
        --quiet
        -t
        -A
        -c
        $probe
    ]

    wait-until $description --timeout $timeout --interval $interval {||
        let result = psql ...$args | complete

        $result.exit_code == 0 and ($result.stdout | str trim) == t
    }
}

# Return the psql arguments for one PostgreSQL readiness probe.
@example "Construct probe arguments" { postgres-ready-args postgresql://localhost/example }
export def postgres-ready-args [dsn?: string]: nothing -> list<string> {
    let args = [
        --no-psqlrc
        --quiet
        -t
        -A
        -c
        'SELECT 1'
    ]

    if $dsn == null {
        return $args
    }

    [$dsn ...$args]
}

# Wait until PostgreSQL accepts connections or fail after the configured timeout.
@example "Wait for PostgreSQL" { wait-for-postgres postgresql://localhost/example }
export def wait-for-postgres [
    dsn?: string
    --timeout: duration = 10min
    --interval: duration = 2sec
    --probe: closure
]: nothing -> nothing {
    let args = postgres-ready-args $dsn

    wait-until PostgreSQL --timeout $timeout --interval $interval {||
        let result = if $probe == null {
            psql ...$args | complete
        } else {
            do $probe $args
        }

        $result.exit_code == 0
    }
}

# Quote a PostgreSQL identifier for use in rendered SQL.
@example "Quote an identifier" { quote-identifier orders } --result '"orders"'
export def quote-identifier [value: string]: nothing -> string {
    let escaped = $value | str replace --all '"' '""'

    $'"($escaped)"'
}

# Quote a PostgreSQL literal for use in rendered SQL.
@example "Quote a SQL literal" { quote-literal orders } --result "'orders'"
export def quote-literal [value: string]: nothing -> string {
    let escaped = $value | str replace --all "'" "''"

    $"'($escaped)'"
}

# Execute one PostgreSQL statement with bound psql variables.
export def run-sql [
    query: string
    --dsn: string
    --vars: record = {}
    --single-transaction
]: nothing -> nothing {
    let dsn = if $dsn == null { $env.PG_DATABASE_URL } else { $dsn }
    let var_args = $vars | items {|k v| [--set $"($k)=($v)"] } | flatten
    let transaction_args = if $single_transaction { [--single-transaction] } else { [] }
    $query
    | psql $dsn --no-psqlrc --quiet -v ON_ERROR_STOP=1 ...$transaction_args ...$var_args
    | complete
    | check-result 'SQL execution'
    | ignore
}

# Return the configured object-store endpoint with an explicit scheme.
@example "Normalize an object-store endpoint" { with-env {S3_ENDPOINT: 'localhost:8333', S3_USE_SSL: 'false'} { endpoint-url } } --result http://localhost:8333
export def endpoint-url []: nothing -> string {
    let endpoint = $env.S3_ENDPOINT

    if ($endpoint | str starts-with http) {
        return $endpoint
    }

    let scheme = if ($env.S3_USE_SSL? | default 'false') == 'true' { 'https' } else { 'http' }

    $'($scheme)://($endpoint)'
}

# Return the configured object-store environment with AWS credential defaults.
@example "Inspect an object-store backend" { with-env {S3_ENDPOINT: 'localhost:8333'} { rclone-env --access-key example --secret-key example | get RCLONE_CONFIG_STORE_TYPE } } --result s3
export def rclone-env [--access-key: string, --secret-key: string]: nothing -> record {
    let endpoint = endpoint-url

    if ($endpoint | str contains googleapis.com) {
        return {
            RCLONE_CONFIG_STORE_TYPE: 'google cloud storage'
            RCLONE_CONFIG_STORE_SERVICE_ACCOUNT_FILE: $env.GOOGLE_APPLICATION_CREDENTIALS
            RCLONE_CONFIG_STORE_BUCKET_POLICY_ONLY: 'true'
        }
    }

    {
        RCLONE_CONFIG_STORE_TYPE: s3
        RCLONE_CONFIG_STORE_PROVIDER: Other
        RCLONE_CONFIG_STORE_ENDPOINT: $endpoint
        RCLONE_CONFIG_STORE_ACCESS_KEY_ID: (if $access_key == null { $env.AWS_ACCESS_KEY_ID } else { $access_key })
        RCLONE_CONFIG_STORE_SECRET_ACCESS_KEY: (if $secret_key == null { $env.AWS_SECRET_ACCESS_KEY } else { $secret_key })
        RCLONE_CONFIG_STORE_FORCE_PATH_STYLE: 'true'
        RCLONE_CONFIG_STORE_REGION: auto
        RCLONE_CONFIG_STORE_NO_CHECK_BUCKET: 'true'
    }
}

# Return the S3 folder name of a schema, as the sync names it: the short name in the project default, and project_short in another.
@example "Read a data folder" { data-folder sales__orders } --result sales_orders
export def data-folder [schema: string]: nothing -> string {
    let parts = $schema | split row __ --number 2

    match $parts {
        [_] => $schema
        ['default', $short] => $short
        [$project, $short] => $'($project)_($short)'
    }
}

# Return a schema data path while refusing names outside the catalog folder.
@example "Locate schema data files" { data-prefix bucket ducklake sales__orders } --result store:bucket/ducklake/sales_orders
export def data-prefix [bucket: string, catalog_path: string, schema: string]: nothing -> string {
    if ($schema | is-empty) or $schema =~ '/|\.\.' {
        fail $'Refusing to purge the data of the schema "($schema)"'
    }

    $'store:($bucket)/($catalog_path)/(data-folder $schema)'
}

# The fields that a JWKS key of each type needs, next to its kid.
const KEY_FIELDS = {
    RSA: [n e]
    EC: [crv x y]
    OKP: [crv x]
}

# Return whether a JWKS key has a kid, a known type, and every field of that type.
@example "Validate an RSA key shape" { {kid: example, kty: RSA, n: modulus, e: AQAB} | jwks-key-valid } --result true
export def jwks-key-valid []: record -> bool {
    let key = $in
    let fields = if $key.kty? == null {
        null
    } else {
        $KEY_FIELDS | get --optional $key.kty
    }

    $fields != null and (
        [kid ...$fields]
        | all {|field| ($key | get --optional $field) not-in [null ''] }
    )
}

# Return the identifiers of running sync pods that have no deletion timestamp.
@example "Read live worker identifiers" { {items: [
    {metadata: {uid: worker}, status: {phase: Running}}
]} | live-executor-ids } --result [worker]
export def live-executor-ids []: record -> list<string> {
    get items
    | where $it.status.phase == Running
    | where $it.metadata.deletionTimestamp? == null
    | get metadata.uid
}

# Return the rclone settings that check one bucket. The bucket check stays on, except for Google Cloud Storage.
export def bucket-remote-env []: nothing -> record {
    let remote = rclone-env --access-key $env.S3_ACCESS_KEY --secret-key $env.S3_SECRET_KEY

    if (endpoint-url | str contains googleapis.com) {
        $remote
    } else {
        $remote | upsert RCLONE_CONFIG_STORE_NO_CHECK_BUCKET 'false'
    }
}

# Read, write and delete one object, to prove that the credentials work on the bucket.
export def verify-bucket [bucket: string]: nothing -> nothing {
    let probe = $'.data-proxy-s3-probe-(random uuid)'

    rclone lsf $'store:($bucket)'
    rclone touch $'store:($bucket)/($probe)'
    rclone cat $'store:($bucket)/($probe)' | ignore
    rclone deletefile $'store:($bucket)/($probe)'
}
