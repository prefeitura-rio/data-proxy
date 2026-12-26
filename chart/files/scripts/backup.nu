#!/usr/bin/env nu

# Dump every table of backup.nuon to the object store, then prune the access audit. A failed table stops the backup before the prune.

use std/log
use lib.nu [fail rclone-env run-sql]

try {
    load-env {RCLONE_CONFIG: /dev/null}
    load-env (rclone-env)

    let object_date = date now | format date %Y-%m-%d
    let remote_prefix = $'store:($env.S3_BUCKET)/($env.BACKUP_PREFIX)/($object_date)'
    let databases = open ($env.FILE_PWD | path join backup.nuon)

    log info 'Backup started'

    for database in $databases {
        let dsn = $env | get --optional $database.url

        for table in $database.tables {
            let file = $'/tmp/($table).dump'

            log info $'Backup table dump started: table=($table)'
            pg_dump $dsn --format=custom --no-owner --no-acl --enable-row-security --table=($table) --data-only --file=($file)

            log info $'Backup file upload started: table=($table)'
            rclone copyto $file $'($remote_prefix)/($table).dump'

            rm --force $file
        }
    }

    log info 'Access log retention pruning started'
    run-sql "CALL access.prune_log(:'retention'::interval)" --vars {retention: $"($env.ACCESS_LOG_RETENTION_DAYS) days"}

    log info 'Backup completed'
} catch {|err|
    fail $'Back up the tables and prune the access audit: ($err.msg)'
}
