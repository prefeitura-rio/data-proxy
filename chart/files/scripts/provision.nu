#!/usr/bin/env nu

# Reconcile the configured schemas with the database schemas, the catalog reader roles, the data files and PostgREST.

use std/log
use duckdb.nu connections
use lib.nu [
    check-result
    data-prefix
    fail
    query-sql
    quote-literal
    rclone-env
    run-sql
    wait-for-postgres
]

# Ask the database for the plan: the configured schemas, the missing ones, the orphans and the served list.
def read-plan []: nothing -> record {
    let query = 'SELECT schemas.plan(' + (quote-literal $env.AUTH_SERVING_ROLE) + ')'

    try {
        query-sql $query | from json
    } catch {|err|
        fail $'The provisioning plan is not JSON: ($err.msg)'
    }
}

try {
    let all = $env.PROVISION_ALL? == 'true'

    log info 'Schema provisioning started'

    wait-for-postgres $env.PG_DATABASE_URL

    let plugin = open ($env.PLUGINS_CONFIG_DIR | path join data-proxy.json) | get pg_data_proxy_duckdb
    let connections = $plugin.sources? | default {} | connections | to json --raw
    run-sql "SELECT config.provision_connections(:'connections'::jsonb); SELECT backends.duckdb__provision_connections(:'connections'::jsonb)" --single-transaction --vars {connections: $connections}

    for pass in 0..2 {
        let plan = read-plan
        let pending = if $all and $pass == 0 { $plan.names } else { $plan.pending }

        if $pass > 0 and ($pending | is-empty) and ($plan.removed | is-empty) {
            break
        }

        if ($pending | is-not-empty) {
            let names = $pending | str join ','

            run-sql "SELECT provision.create_reader(s, :'signer', :'writer') FROM unnest(string_to_array(:'names', ',')) AS s" --dsn $env.DUCKLAKE_ADMIN_URL --vars {
                names: $names
                signer: $env.AUTH_SIGNER_ROLE
                writer: $env.PGUSER
            }
            run-sql "SELECT schemas.add(s, :'role') FROM unnest(string_to_array(:'names', ',')) AS s" --vars {names: $names, role: $env.AUTH_USER_ROLE}

            log info $'Provisioned schemas: ($names)'
        }

        if $plan.current != $plan.served {
            run-sql "SELECT postgrest.serve(:'role', :'schemas'); SELECT postgrest.reload()" --single-transaction --vars {role: $env.AUTH_SERVING_ROLE, schemas: $plan.served}

            log info $'PostgREST serves: ($plan.served)'
        }

        if ($plan.removed | is-not-empty) {
            let names = $plan.removed | str join ','

            for schema in $plan.removed {
                let prefix = data-prefix $env.S3_BUCKET $plugin.ducklake.catalogPath $schema
                let purged = with-env ({RCLONE_CONFIG: /dev/null} | merge (rclone-env)) {
                    rclone purge $prefix | complete
                }

                if $purged.exit_code not-in [0 3] {
                    fail $'Failed to purge ($prefix): ($purged.stderr | str trim)'
                }
            }

            run-sql "SELECT provision.drop_schema(s) FROM unnest(string_to_array(:'names', ',')) AS s" --dsn $env.DUCKLAKE_ADMIN_URL --vars {names: $names}
            run-sql "SELECT schemas.remove(s) FROM unnest(string_to_array(:'names', ',')) AS s" --vars {names: $names}

            log info $'Removed the schemas: ($names)'
        }
    }

    log info 'Schema provisioning completed'
} catch {|err|
    fail $'Provision the schemas: ($err.msg)'
}
