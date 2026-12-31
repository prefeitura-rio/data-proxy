#!/usr/bin/env nu

# Build the offline notebook site: export the notebook, bundle the page scripts, and add DuckDB-WASM with its Parquet extension.

use std/log

# Log an error and stop the script with contextual failure details.
def fail [message: string]: nothing -> error {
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

try {
    let output = $env.OUTPUT | path expand
    let exported = $env.EXPORTED?

    cd $env.FILE_PWD

    rm --recursive --force $output

    if $exported == null {
        marimo export html-wasm notebooks/query.py --output $output --mode edit --offline --force --no-sandbox
    } else {
        cp --recursive $exported $output
        chmod --recursive u+w $output
    }

    for bundle in [
        {input: src/helper.ts, format: esm}
        {input: src/bridge.ts, format: iife}
    ] {
        node_modules/.bin/rolldown $bundle.input --dir $output --format $bundle.format --platform browser
    }

    let duckdb = $output | path join duckdb
    let extension_folder = $duckdb | path join ext $env.DUCKDB_VERSION wasm_eh

    mkdir $extension_folder
    cp $env.PARQUET ($extension_folder | path join parquet.duckdb_extension.wasm)

    for file in [duckdb-browser-eh.worker.js duckdb-eh.wasm] {
        cp ([node_modules @duckdb duckdb-wasm dist $file] | path join) $duckdb
    }
} catch {|err|
    fail $'Build the notebook site: ($err.msg)'
}
