#!/usr/bin/env nu

# Shared CI command and error handling.

# Raise a fatal CI error.
export def fail [message: string]: nothing -> error {
    error make {
        msg: $message
        labels: [
            {
                text: 'failed here'
                span: (metadata $message).span
            }
        ]
    }
}

# Run a command and preserve its failure.
export def --wrapped checked [label: string, ...command: string]: nothing -> string, string -> string {
    let input = $in

    let result = $input | ^($command | first) ...($command | skip 1) | complete

    if $result.exit_code != 0 { fail $'($label): ($result.stderr | str trim)' }

    $result.stdout
}
