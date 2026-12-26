use lib.nu [checked fail]

# Validate documentation references against the repository metadata.
def "main lint references" [...documents: path]: nothing -> nothing {
    try {
        let documents = if ($documents | is-empty) { glob docs/**/*.md } else { $documents }
        let tasks = checked 'List the repository tasks' devenv --profile default tasks list --json | from json | get name
        let prefixes = $tasks | each { split row ':' | first } | uniq
        let values = open chart/values.yaml
        let roots = $values | columns
        let migrations = glob migrations/**/*.sql | path basename
        let versions = $migrations | parse --regex '^(?P<number>[0-9]+)_' | get number | into int | uniq
        mut problems = []

        for document in $documents {
            let text = open --raw $document
            let numbers = $text | parse --regex '(?i)\bmigrations?\s+(?P<versions>[0-9]+(?:(?:,\s*(?:and\s+)?|\s+and\s+|\s+to\s+|–|-)[0-9]+)*)' | get versions | str join ' ' | parse --regex '(?P<number>[0-9]+)' | get number | into int | uniq
            for number in $numbers {
                if $number not-in $versions {
                    $problems = $problems | append $'($document): missing migration ($number)'
                }
            }
            let filenames = $text | parse --regex '\b(?P<filename>[0-9]+_[a-zA-Z0-9_-]+\.sql)\b' | get filename | uniq
            for filename in $filenames {
                if $filename not-in $migrations {
                    $problems = $problems | append $'($document): missing migration file ($filename)'
                }
            }
            let references = $text | lines | each {|line|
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

# Check the project structure of chart configuration examples.
def "main lint examples" [...documents: path]: nothing -> nothing {
    try {
        let documents = if ($documents | is-empty) { glob docs/**/*.md } else { $documents }
        for document in $documents {
            let blocks = open --raw $document | parse --regex '(?ms)^```(?:yaml|yml)[ \t]*\r?\n(?P<example>.*?)^```[ \t]*\r?$'
            for block in ($blocks | enumerate) {
                let example = $block.item.example | from yaml
                let sync = $example | get --optional sync
                if not ($sync | describe | str starts-with 'record') { continue }
                if 'config' not-in ($sync | columns) { continue }
                let config = $sync.config
                let message = $'($document): YAML example ($block.index + 1) must use sync.config.projects.<project>.schemas'
                if not ($config | describe | str starts-with 'record') { fail $message }
                if 'schemas' in ($config | columns) { fail $message }
                let projects = $config | get --optional projects
                if not ($projects | describe | str starts-with 'record') { fail $message }
                for project in ($projects | values) {
                    if not ($project | describe | str starts-with 'record') { fail $message }
                    let schemas = $project | get --optional schemas
                    if not ($schemas | describe | str starts-with 'record') { fail $message }
                }
            }
        }
    } catch {|err|
        fail $'Check documentation examples: ($err.msg)'
    }
}

# Show the documentation commands.
def main []: nothing -> nothing {
    help main
}
