use lib.nu [read-data read-text write-text fail]

# Generate Mermaid diagrams for owned database tables.
def main []: nothing -> nothing {
    let configs = read-data ($env.DEVENV_ROOT | path join docs .tbls.yaml)

    for config in ($configs | values) {
        for entry in ($config.viewpoints | enumerate) {
            let file = $env.DEVENV_ROOT | path join docs diagrams $'($entry.item.name).mmd'
            let result = $config | to yaml | tbls out --config /dev/stdin --format mermaid --viewpoint $entry.index --out $file | complete

            if $result.exit_code != 0 {
                let reason = [$result.stdout $result.stderr] | each { str trim } | compact --empty | str join ' '

                fail $'tbls for ($file | path basename) failed: ($reason). Start the local console stack, then run `devenv --profile console tasks run docs:diagrams`.'
            }

            $'%% ($entry.item.desc)(char nl)((read-text $file) | str trim)(char nl)' | write-text $file --force
        }
    }
}
