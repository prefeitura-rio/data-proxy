#!/usr/bin/env nu

# Persist the DuckDB secrets: the S3 credentials and the catalog reader login.

use std/log
use lib.nu [fail run-sql wait-for-sql]

try {
    wait-for-sql 'The DuckLake configuration function' "SELECT to_regprocedure('backends.duckdb__configure_ducklake(text,text,text,boolean,integer,text)') IS NOT NULL" --dsn $env.PG_DATABASE_URL

    run-sql "SELECT backends.duckdb__configure_ducklake(:'key', :'secret', :'endpoint', :'ssl'::boolean, :'port'::integer, :'password')" --vars {
        key: $env.AWS_ACCESS_KEY_ID
        secret: $env.AWS_SECRET_ACCESS_KEY
        endpoint: $env.S3_ENDPOINT
        ssl: $env.S3_USE_SSL
        password: $env.DUCKDB_PASSWORD
        port: ($env.CATALOG_PORT? | default 5432)
    }

    log info 'DuckLake S3 and catalog reader secret configuration completed'
} catch {|err|
    fail $'Configure the DuckLake secrets: ($err.msg)'
}
