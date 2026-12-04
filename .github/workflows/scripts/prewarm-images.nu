#!/usr/bin/env nu

# Start detached test-image preparation.

use lib.nu [checked fail]

try {
    let state = $env.RUNNER_TEMP | path join data-proxy-prewarm

    mkdir $state

    let podman = $state | path join podman
    mkdir $podman
    checked 'Protect Podman state' chmod 700 $podman | ignore

    let storage = $podman | path join storage.conf
    {
        storage: {
            driver: overlay
            graphroot: ($podman | path join storage)
            runroot: ($podman | path join run)
        }
    } | to toml | save --force $storage

    $env.CONTAINERS_STORAGE_CONF = $storage

    let info = checked 'Initialize rootless Podman' podman info --format json | from json
    if not $info.host.security.rootless { fail 'Test images require rootless Podman' }

    $'CONTAINERS_STORAGE_CONF=($storage)(char nl)' | save --append $env.GITHUB_ENV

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
