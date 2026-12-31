#!/usr/bin/env nu

# Wait for one dependency: PostgreSQL, a SQL probe or an object-store bucket.

use std/log
use lib.nu [bucket-remote-env verify-bucket wait-for-postgres wait-for-sql wait-until]

# Wait for one dependency: run the subcommand postgres, sql or s3.
def main []: nothing -> nothing {
    help main
}

# Wait until PostgreSQL accepts connections.
def "main postgres" []: nothing -> nothing {
    wait-for-postgres
}

# Wait until PROBE succeeds against the configured PostgreSQL connection, or against PROBE_URL.
def "main sql" []: nothing -> nothing {
    let name = $env.PROBE_NAME
    let probe = $env.PROBE
    let url = $env.PROBE_URL?

    if $url == null {
        wait-for-sql $name $probe
        return
    }

    wait-for-sql $name $probe --dsn $url
}

# Wait until the configured bucket exists and the credentials work on it.
def "main s3" []: nothing -> nothing {
    let bucket = $env.S3_BUCKET

    log info $'S3 bucket wait started: bucket=($bucket)'

    with-env ({RCLONE_CONFIG: /dev/null} | merge (bucket-remote-env)) {
        wait-until $'S3 bucket ($bucket)' --timeout ($env.S3_BOOTSTRAP_TIMEOUT | into duration) --interval ($env.S3_BOOTSTRAP_RETRY | into duration) {||
            try {
                verify-bucket $bucket

                true
            } catch {|err|
                log warning $'S3 bucket is not ready: bucket=($bucket) error=($err.msg)'
                false
            }
        }
    }
}
