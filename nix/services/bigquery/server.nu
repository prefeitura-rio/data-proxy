#!/usr/bin/env nu

# Run the BigQuery emulator and its TLS gateway until one of them stops.

# Run a command in a job and report its exit code to the main job. The command stops with this process.
def spawn-service [name: string, ...command: string]: nothing -> int {
    job spawn --description $name {
        let code = try {
            setpriv --pdeathsig TERM ...$command out+err> /dev/stderr
            0
        } catch {|err|
            $err.exit_code? | default 1
        }

        {name: $name, code: $code} | job send 0
    }
}

let emulator = [
    bigquery-emulator
    '--host=127.0.0.1'
    '--project=test'
    $'--data-from-yaml=($env.SEED)'
    $'--port=($env.REST_PORT)'
    $'--grpc-port=($env.GRPC_PORT)'
]

let gateway = [nginx '-p' $env.STATE_DIR '-c' $env.NGINX_CONFIG]

let jobs = [
    (spawn-service emulator ...$emulator)
    (spawn-service gateway ...$gateway)
]

let stopped = job recv

print --stderr $'The BigQuery ($stopped.name) stopped with exit code ($stopped.code).'

for id in $jobs {
    try { job kill $id }
}

exit 1
