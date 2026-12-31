#!/usr/bin/env nu

# Look for orphaned DBOS workflows on a timer, and stop with an error when a scan fails.

use std/log
use lib.nu [check-result fail live-executor-ids run-sql]

# Return the identifiers of the sync pods that are alive.
def current-executor-ids []: nothing -> list<string> {
    try {
        kubectl get pods --namespace $env.KUBERNETES_NAMESPACE --selector app.kubernetes.io/component=sync --output json
        | complete
        | check-result 'Listing of the sync pods'
        | from json
        | live-executor-ids
    } catch {|err|
        fail $'Cannot list the sync pods: ($err.msg)'
    }
}

try {
    let interval = $'($env.DBOS_RECOVERY_INTERVAL_SECONDS)sec' | into duration
    let grace = $env.DBOS_RECOVERY_GRACE_SECONDS
    let application = $env.DBOS_APPLICATION_NAME? | default data-proxy-sync

    log info $'Workflow recovery started: interval=($interval) grace=($grace)sec'

    loop {
        let executor_ids = current-executor-ids

        log info $'Workflow recovery scan started: live_executors=($executor_ids | length) executor_ids=($executor_ids | to json) grace=($grace)sec'

        run-sql "CALL syncs.recover_orphaned_workflows(:'live'::jsonb, :'grace'::integer * interval '1 second', :'application')" --vars {
            live: ($executor_ids | to json --raw)
            grace: $grace
            application: $application
        }

        log info $'Workflow recovery is waiting: sleep=($interval)'
        sleep $interval
    }
} catch {|err|
    fail $'Workflow recovery failed: exiting=true error=($err.msg)'
}
