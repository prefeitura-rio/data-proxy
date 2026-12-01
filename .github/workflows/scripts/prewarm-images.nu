#!/usr/bin/env nu

# Start detached test-image preparation.

use lib.nu fail

try {
    let state = $env.RUNNER_TEMP | path join data-proxy-prewarm

    mkdir $state

    for pattern in ['*.status' '*.status.tmp' '*.pid'] {
        for file in (glob ($state | path join $pattern)) { rm --force $file }
    }

    let postgres = $'localhost/data-proxy-test-pg:((open --raw Containerfile.postgres | hash sha256) | str substring 0..<12)'

    let keycloak = if ($env.KEYCLOAK? | default 'false') == 'true' { $'localhost/data-proxy-test-kc:((open --raw Containerfile.kc | hash sha256) | str substring 0..<12)' } else { '' }

    let images = [
        {
            kind: postgres
            image: $postgres
            mode: build
            recipe: Containerfile.postgres
        }
        ...(if ($keycloak | is-empty) { [] } else { [{
            kind: keycloak, image: $keycloak
            mode: (if ($env.CACHE_HIT? | default 'false') == 'true' { 'load' } else { 'build' })
            recipe: (if ($env.CACHE_HIT? | default 'false') == 'true' { $env.HOME | path join .cache data-proxy keycloak-image.tar } else { 'Containerfile.kc' })
        }] })
    ]

    let worker = $env.FILE_PWD | path join prepare-image.nu

    for image in $images {
        let log = $state | path join $'($image.kind).log'

        with-env {
            STATUS_FILE: ($state | path join $'($image.kind).status')
            PID_FILE: ($state | path join $'($image.kind).pid')
            PREPARE_MODE: $image.mode
            RECIPE: ($image.recipe | path expand)
            IMAGE: $image.image
        } {
            do --capture-errors {
                setsid --fork nohup $nu.current-exe --no-config-file $worker out+err> $log
            }
        }
    }
    [$'postgres-image=($postgres)' $'keycloak-image=($keycloak)'] | append "" | str join (char nl) | save --append $env.GITHUB_OUTPUT
} catch {|err|
    fail $'Start detached test-image preparation: ($err.msg)'
}
