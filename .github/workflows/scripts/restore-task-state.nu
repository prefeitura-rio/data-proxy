#!/usr/bin/env nu

# Restore a validated SQLite snapshot or use cold task state.

use lib.nu fail

try {
    let state = $env.STATE_DIR

    mkdir $state

    let target = $state | path join tasks.db

    let snapshot = $env.SNAPSHOT_DIR | path expand | path join tasks.db

    for suffix in ['' -wal -shm] { rm --force $'($target)($suffix)' }

    if $env.FORCE_CHECKS != 'true' and ($snapshot | path exists) {
        try {
            let valid = sqlite3 -readonly $snapshot 'PRAGMA quick_check;' | complete

            if $valid.exit_code != 0 or ($valid.stdout | str trim) != ok { fail 'Task snapshot failed integrity validation' }

            let escaped = $target | str replace --all '"' '""'

            let backup = sqlite3 -readonly $snapshot $'.backup "($escaped)"' | complete

            if $backup.exit_code != 0 { fail $backup.stderr }
        } catch {|err|
            print $'::warning::Discarding invalid task state: ($err.msg)'

            for suffix in ['' -wal -shm] { rm --force $'($target)($suffix)' }
        }
    }
} catch {|err| fail $'Restore a validated SQLite snapshot or use cold task state: ($err.msg)' }
