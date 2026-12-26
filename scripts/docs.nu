use lib.nu [checked fail]

# Validate repository paths, task names and chart values in inline documentation code.
def "main lint references" [...documents: path]: nothing -> nothing {
    try {
        let documents = if ($documents | is-empty) { glob docs/**/*.md } else { $documents }
        let tasks = checked 'List the repository tasks' devenv --profile default tasks list --json | from json | get name
        let prefixes = $tasks | each { split row ':' | first } | uniq
        let values = open chart/values.yaml
        let roots = $values | columns
        mut problems = []

        for document in $documents {
            let references = open --raw $document | lines | each {|line|
                $line | parse --regex '`(?P<reference>[^`\r\n]+)`'
                | each {|entry| $entry | insert chart ($line =~ '(?i)chart (value|setting)s?') }
            } | flatten | uniq
            for entry in $references {
                let reference = $entry.reference
                if $reference =~ '^(chart|console|docs|k3d|k6|migrations|nix|plugin|provider|proxy|scripts|\.github)/[a-zA-Z0-9_./*-]+$' {
                    let ignored = [$reference $'($reference)/'] | str join (char nl) | ^git check-ignore --stdin | complete
                    if not ($reference | path exists) and (glob ($reference | into glob) | is-empty) and $ignored.exit_code != 0 {
                        $problems = $problems | append $'($document): missing path ($reference)'
                    }
                } else if $reference =~ '^[a-z][a-z0-9_-]*(:[a-z0-9_-]+)+$' and ($reference | split row ':' | first) in $prefixes {
                    if $reference not-in $tasks {
                        $problems = $problems | append $'($document): missing task ($reference)'
                    }
                } else if $entry.chart and $reference =~ '^[a-zA-Z][a-zA-Z0-9_]*(\.[a-zA-Z][a-zA-Z0-9_]*)+$' and ($reference | split row '.' | first) in $roots {
                    let exists = try {
                        $values | get ($reference | split row '.' | into cell-path) | ignore
                        true
                    } catch { false }
                    if not $exists {
                        $problems = $problems | append $'($document): missing chart value ($reference)'
                    }
                }
            }
        }
        if ($problems | is-not-empty) {
            fail ($problems | str join (char nl))
        }
    } catch {|err|
        fail $'Check documentation references: ($err.msg)'
    }
}

# Show the documentation commands.
def main []: nothing -> nothing {
    help main
}
