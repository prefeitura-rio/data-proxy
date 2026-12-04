#!/usr/bin/env nu

# Prepare one detached test image and publish its completion record.

use std/log
use lib.nu fail

try {
    let status = $env.STATUS_FILE

    let pid = $env.PID_FILE

    $nu.pid | into string | save --force $pid

    let context = mktemp --directory

    let exit_code = try {
        let result = match $env.PREPARE_MODE {
            build => {
                podman build --file $env.RECIPE --tag $env.IMAGE $context | complete
            }
            load => {
                podman load --input $env.RECIPE | complete
            }
            _ => { fail 'Unknown image preparation mode' }
        }

        print $result.stdout

        if $result.exit_code != 0 { fail $result.stderr }

        let verified = podman image exists $env.IMAGE | complete

        if $verified.exit_code != 0 { fail $verified.stderr }
        0
    } catch {|err|
        log error $err.msg
        1
    } finally {
        rm --recursive --force $context
    }

    $exit_code | into string | save --force $'($status).tmp'

    mv --force $'($status).tmp' $status

    exit $exit_code
} catch {|err| fail $err.msg }
