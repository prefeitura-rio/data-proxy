#!/usr/bin/env nu

# Wait for detached image preparation and fail before tests.

use lib.nu fail

let postgres = $env.POSTGRES_IMAGE?

if ($postgres | is-empty) { fail 'The prewarm action did not return a PostgreSQL image' }

let state = $env.RUNNER_TEMP | path join data-proxy-prewarm
let timeout = $'($env.PREWARM_TIMEOUT? | default "900")sec' | into duration

if $timeout <= 0sec { fail 'The image preparation timeout must be positive' }

let images = [
    {kind: postgres, image: $postgres}
    ...(
        if ($env.KEYCLOAK_IMAGE? | is-empty) {
            []
        } else {
            [
                {kind: keycloak, image: $env.KEYCLOAK_IMAGE}
            ]
        }
    )
]

for image in $images {
    try {
        let status = $state | path join $'($image.kind).status'

        let pidfile = $state | path join $'($image.kind).pid'

        let deadline = (date now) + $timeout

        while not ($status | path exists) {
            if (date now) >= $deadline { fail $'Timed out waiting for ($image.kind) image preparation' }

            if ($pidfile | path exists) {
                let pid = open --raw $pidfile | str trim | into int

                if not (ps | any {|process| $process.pid == $pid and $process.status != Zombie}) and not ($status | path exists) {
                    fail $'The ($image.kind) image process exited without a completion record'
                }
            }
            sleep 100ms
        }

        if (open --raw $status | str trim) != '0' { fail $'The ($image.kind) test image preparation failed' }

        let exists = podman image exists $image.image | complete

        if $exists.exit_code != 0 { fail $'The expected test image is missing: ($image.image)' }
    } catch {|err|
        let log = $state | path join $'($image.kind).log'

        if ($log | path exists) {
            open --raw $log | decode utf-8 | print
        }

        fail $err.msg
    }
}
