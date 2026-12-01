use lib.nu [check-result fail]

# Validate native Nu syntax and block runtime errors while keeping suggestions advisory.
def main []: nothing -> nothing {
    let roots = [
        .github/workflows/scripts
        helm/files
        scripts
        k3d/manifests/files
        console/notebooks
    ]
    let scripts = $roots | each {|root| glob $'($root)/**/*.nu' --exclude ['**/node_modules/**' '**/.venv/**'] } | flatten
    let temporary = mktemp --directory

    try {
        mut inline_files = []
        let documents = [
            ...(glob .github/workflows/*.yaml)
            ...(glob .github/actions/**/action.yaml)
        ]

        for file in $documents {
            let document = open $file
            let jobs = $document.jobs? | default {composite: {steps: ($document.runs?.steps? | default [])}}

            for job in ($jobs | transpose name config) {
                let default_shell = $job.config.defaults?.run?.shell? | default ($document.defaults?.run?.shell? | default '')

                for step in ($job.config.steps? | default [] | enumerate) {
                    let shell = $step.item.shell? | default $default_shell
                    let code = $step.item.run? | default ''

                    if $shell =~ '(^|\s)nu(\s|$)' and ($code | str contains (char nl)) {
                        let origin = $file | path relative-to $env.PWD | str replace --all / __
                        let target = $temporary | path join $'inline-($origin)-($job.name)-($step.index).nu'

                        $code | save $target
                        $inline_files = $inline_files | append $target
                    }
                }
            }
        }

        for file in ($scripts | append $inline_files) {
            let diagnostics = nu --no-config-file --include-path ($env.PWD | path join .github/workflows/scripts) --ide-check 100 $file
            | complete
            | check-result $'Nu parser for ($file)'
            | lines
            | each {|line| try { $line | from json --strict } catch {|err| fail $'Cannot parse Nu diagnostics for ($file): ($err.msg)' } }
            | where type == diagnostic and severity == Error

            if ($diagnostics | is-not-empty) {
                print $diagnostics
                fail $'Nu syntax errors in ($file)'
            }
        }

        let findings = nu-lint --format compact --config .nu-lint.toml ...$roots ...$inline_files
        | complete
        | check-result nu-lint
        | lines
        | where $it =~ '^\S+:\d+:\d+: '

        let visible = $findings | where $it =~ ': (warning|error)\('
        if ($visible | is-not-empty) { print ($visible | str join (char nl)) }
        if ($findings | any {$in =~ ': error\(' }) { fail 'nu-lint reported runtime errors' }
    } finally {
        rm --recursive --force $temporary
    }
}
