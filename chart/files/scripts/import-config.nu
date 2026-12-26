#!/usr/bin/env nu

# Import the values file once, when the console configuration is empty.

use std/log
use lib.nu [check-result fail query-sql wait-for-postgres]

try {
    wait-for-postgres $env.PG_DATABASE_URL

    let bootstrap = open --raw $env.SYNC_CONFIG_PATH | decode utf-8 | from json
    if ($bootstrap | columns) != [projects] {
        fail 'The configuration document requires one projects object'
    }
    let configured = query-sql 'SELECT count(*) FROM config.schemas' | into int

    if ($bootstrap.projects | is-empty) or $configured > 0 {
        log info 'The import of the values file is not needed'
    } else {
        "BEGIN; SELECT rbac.load(); SELECT config.current(document => :'document'::jsonb); COMMIT;"
        | psql $env.PG_DATABASE_URL --no-psqlrc --quiet -v ON_ERROR_STOP=1 --set $"document=($bootstrap | to json --raw)"
        | complete
        | check-result 'Import of the values file'
        | ignore

        log info 'The values file filled the empty configuration'
    }
} catch {|err|
    fail $'Import the values file: ($err.msg)'
}
