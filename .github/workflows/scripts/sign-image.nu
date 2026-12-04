#!/usr/bin/env nu

# Sign a published image digest with bounded transient-failure handling.

use std/log
use lib.nu fail

try {
    let image = $'($env.IMAGE)@($env.DIGEST)'

    mut signed = false

    for attempt in 1..3 {
        let result = cosign sign --yes $image | complete

        if $result.exit_code == 0 {
            $signed = true
            break
        }

        log warning $result.stderr

        log warning $'Signing failed on attempt ($attempt).'
        sleep ($'($attempt * 20)sec' | into duration)
    }

    if not $signed { fail 'Image signing failed' }
} catch {|err|
    fail $'Sign a published image digest with bounded transient-failure handling: ($err.msg)'
}
