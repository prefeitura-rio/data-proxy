#!/usr/bin/env nu

# Clean the stale objects of every schema in the configuration, and prune the old workflows.

use std/log
use lib.nu [fail schema-list run-sql sync-config]

try {
    log info 'Database maintenance started'

    let config = sync-config

    for schema in ($config | schema-list) {
        run-sql "CALL schemas.cleanup(:'config'::jsonb, :'schema')" --vars {
            config: ($config | to json --raw)
            schema: $schema
        }
    }

    run-sql "CALL syncs.prune_workflows(:'retention'::interval)" --vars {
        retention: $"($env.WORKFLOW_RETENTION_DAYS) days"
    }

    log info 'Database maintenance completed'
} catch {|err|
    fail $'Run the database maintenance: ($err.msg)'
}
