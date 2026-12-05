#!/usr/bin/env nu

# Build the offline notebook site.

# Report an error with caller context.
def fail [message: string]: nothing -> error {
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

# Export the notebook and bundle the site.
def main [
    notebook: path = notebooks/query.py # The marimo notebook to export
    output: path = dist # The folder for the site
    --mode: string = edit # edit lets the user write cells, run makes a read-only page
]: nothing -> nothing {
    try {
        cd $env.FILE_PWD
    } catch {|err|
        fail $'Cannot enter ($env.FILE_PWD): ($err.msg)'
    }

    $env.UV_PROJECT_ENVIRONMENT = ($env.FILE_PWD | path join .venv)

    pnpm install --frozen-lockfile
    uv sync --frozen

    try {
        rm --recursive --force $output
    } catch {|err|
        fail $'Cannot remove ($output): ($err.msg)'
    }

    uv run --frozen marimo export html-wasm $notebook --output $output --mode $mode --offline --force --no-sandbox

    let bundle = node bundle.ts $output | complete

    if $bundle.exit_code != 0 { fail $bundle.stderr }

    let extension_version = $bundle.stdout | str trim

    let duckdb = [$output duckdb] | path join
    let extension_folder = [$duckdb ext $extension_version wasm_eh] | path join

    try {
        mkdir $extension_folder
    } catch {|err|
        fail $'Cannot create ($extension_folder): ($err.msg)'
    }

    try {
        cp src/hide.css $output
    } catch {|err|
        fail $'Cannot copy hide.css: ($err.msg)'
    }

    for file in [duckdb-browser-eh.worker.js duckdb-eh.wasm] {
        try {
            cp ([node_modules @duckdb duckdb-wasm dist $file] | path join) $duckdb
        } catch {|err|
            fail $'Cannot copy ($file): ($err.msg)'
        }
    }

    let extension = 'parquet.duckdb_extension.wasm'
    try {
        http get $'https://extensions.duckdb.org/($extension_version)/wasm_eh/($extension)'
        | save --force ([$extension_folder $extension] | path join)
    } catch {|err|
        fail $'Cannot download ($extension): ($err.msg)'
    }

    let index = [$output index.html] | path join
    try {
        open --raw $index
        | str replace '</head>' '<link rel="stylesheet" href="/hide.css"><script src="/config.js"></script><script src="/bridge.js"></script></head>'
        | save --force $index
    } catch {|err|
        fail $'Cannot update ($index): ($err.msg)'
    }
}
