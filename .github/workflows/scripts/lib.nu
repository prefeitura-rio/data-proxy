#!/usr/bin/env nu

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

# Extract one release section and report file errors with release context.
export def release-notes [changelog: path, tag: string, output: path]: nothing -> nothing {
    try {
        let section = open --raw $changelog
        | lines
        | skip until {|line| $line | str starts-with $'## ($tag) - ' }

        if ($section | is-empty) { fail $'The committed changelog has no section for ($tag)' }

        mkdir ($output | path dirname)

        $section
        | skip 1
        | take until {|line| $line =~ '^## |^- - -$' }
        | prepend ($section | first)
        | str join (char nl)
        | str trim --right
        | append ''
        | str join (char nl)
        | save --force $output
    } catch {|err|
        fail $'Extract release notes for ($tag) from ($changelog) to ($output): ($err.msg)'
    }
}

# Forward stdin and return stdout, or fail with the command label and stderr.
export def --wrapped checked [label: string, ...command: string]: nothing -> string, string -> string {
    ^($command | first) ...($command | skip 1)
    | complete
    | if $in.exit_code != 0 {
        fail $'($label): ($in.stderr | str trim)'
    } else {
        get stdout
    }
}
