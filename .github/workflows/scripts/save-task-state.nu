#!/usr/bin/env nu

# Save a coherent and validated SQLite task snapshot.

use lib.nu fail

try {
    let source = $env.STATE_DIR | path expand | path join tasks.db

    let target = $env.SNAPSHOT_DIR | path join tasks.db

    let saved = $source | path exists

    if $saved {
        mkdir ($target | path dirname)

        rm --force $target

        let valid = sqlite3 -readonly $source 'PRAGMA quick_check;' | complete

        if $valid.exit_code != 0 or ($valid.stdout | str trim) != ok { fail 'Task database failed integrity validation' }

        let escaped = $target | str replace --all '"' '""'

        let backup = sqlite3 -readonly $source $'.backup "($escaped)"' | complete

        if $backup.exit_code != 0 { fail $backup.stderr }
    }
    $'saved=($saved | into string)(char nl)' | save --append $env.GITHUB_OUTPUT
} catch {|err| fail $'Save a coherent and validated SQLite task snapshot: ($err.msg)' }
