use std/assert
use ../lib.nu [
    fail
    read-text
    read-data
    write-text
    make-dirs
    checked
    render-template
]
use ../lib/release.nu [images-changed]
use ../ci/common.nu [write-output write-summary]

# Verify CI outputs preserve Unicode, newlines and existing contents.
def output-files [folder: path]: nothing -> nothing {
    let output = $folder | path join 'job output.txt'
    let summary = $folder | path join 'job summary.txt'
    "existing=true\n" | write-text $output

    with-env {CI_OUTPUT_FILE: $output, GITHUB_STEP_SUMMARY: $summary} {
        write-output version 0.2.0
        write-output label 'São Paulo'
        write-summary 'First line'
        write-summary 'Second line'
    }

    assert equal (read-text $output) "existing=true\nversion=0.2.0\nlabel=São Paulo\n"
    assert equal (read-text $summary) "First line\nSecond line\n"
    assert error { with-env {CI_OUTPUT_FILE: $folder} { write-output invalid target } }
}

# Verify file helpers preserve overwrite policy and reject non-record configuration data.
def source-files [folder: path]: nothing -> nothing {
    let file = $folder | path join source.txt
    'first' | write-text $file
    assert error { 'second' | write-text $file }
    assert equal (read-text $file) first
    'second' | write-text $file --force
    'third' | write-text $file --append
    assert equal (read-text $file) secondthird

    let config = $folder | path join config.json
    '{"value": 1}' | write-text $config
    assert equal (read-data $config).value 1
    '[]' | write-text $config --force
    assert error { read-data $config }
}

# Verify token flags preserve grant fields and reject missing passwords before any request.
def token-flags [folder: path]: nothing -> nothing {
    let root = $env.FILE_PWD | path dirname --num-levels 2
    for case in [
        {
            id: local_default
            arguments: []
            secret: null
            success: true
            fields: [grant_type=client_credentials client_secret=test-secret]
        }
        {
            id: environment_secret
            arguments: []
            secret: from-env
            success: true
            fields: [client_secret=from-env]
        }
        {
            id: explicit_secret
            arguments: [--client-secret explicit]
            secret: from-env
            success: true
            fields: [client_secret=explicit]
        }
        {
            id: password_grant
            arguments: [
                --username
                reader
                --password
                fixture
                --scope
                'openid profile'
            ]
            secret: null
            success: true
            fields: [
                grant_type=password
                username=reader
                password=fixture
                'scope=openid profile'
            ]
        }
        {
            id: optional_password
            arguments: [--password fixture]
            secret: null
            success: true
            fields: [grant_type=client_credentials password=fixture]
        }
        {
            id: missing_password
            arguments: [--username reader]
            secret: null
            success: false
            fields: []
        }
        {
            id: empty_issuer
            arguments: [--issuer '']
            secret: null
            success: false
            fields: []
        }
    ] {
        let work = $folder | path join $case.id
        let bin = $work | path join bin
        let request = $work | path join request.args
        make-dirs $bin
        [
            '#!/bin/sh'
            $'printf "%s\\n" "$@" > ($request | to json --raw)'
            'printf "%s\\n" "{\"access_token\":\"fixture-token\"}"'
        ] | str join (char nl) | write-text ($bin | path join kubectl)
        ['#!/bin/sh' $'printf "%s\\n" ($work | to json --raw)'] | str join (char nl) | write-text ($bin | path join git)
        checked 'Token fixture permissions' chmod +x ($bin | path join kubectl) ($bin | path join git) | ignore
        let result = with-env {PATH: ($env.PATH | prepend $bin), KEYCLOAK_CLIENT_SECRET: $case.secret} {
            try { cd $work } catch {|err| fail $'Cannot enter token fixture: ($err.msg)' }
            ^($nu.current-exe) --no-config-file ($root | path join scripts token.nu) ...$case.arguments | complete
        }
        assert equal ($result.exit_code == 0) $case.success $'($case.id): ($result.stderr)'
        if $case.success {
            let arguments = read-text $request | lines
            for field in $case.fields { assert ($field in $arguments) $case.id }
        } else {
            assert (not ($request | path exists)) $case.id
            if $case.id == missing_password { assert ($result.stderr | str contains '--password is required') }
        }
    }
}

# Verify template rendering preserves text and removes temporary context files after success or failure.
def template-files [folder: path]: nothing -> nothing {
    let template = $folder | path join 'template with spaces.j2'
    let temporary = $folder | path join 'temporary contexts'
    make-dirs $temporary
    "Hello {{ name }}\n" | write-text $template

    let lib = $env.FILE_PWD | path dirname --num-levels 2 | path join scripts lib.nu
    let runner = $folder | path join render.nu
    $'use ($lib | to nuon) [render-template]
def main [template: path, mode: string] {
    let context = match $mode { valid => {name: "São Paulo"}, missing => {}, invalid => {name: {|| true}} }
    render-template $template $context | print --no-newline
}
' | write-text $runner
    for case in [
        {id: valid, success: true}
        {id: missing, success: false}
        {id: invalid, success: false}
    ] {
        let result = with-env {TMPDIR: $temporary} {
            ^($nu.current-exe) --no-config-file $runner $template $case.id | complete
        }
        assert equal ($result.exit_code == 0) $case.success $result.stderr
        if $case.success { assert equal $result.stdout "Hello São Paulo\n" }
        assert equal (glob ($temporary | path join '*')) [] $case.id
    }
}

# Verify Lux failures remain fatal and wrapped actions restore the original lockfile.
def lux-files [folder: path]: nothing -> nothing {
    let root = $env.FILE_PWD | path dirname --num-levels 2
    let original = "{\"dependencies\": {\"rocks\": {}}, \"test_dependencies\": {\"rocks\": {}}}\n"
    for case in [
        {
            id: success
            arguments: [test]
            success: true
            message: ''
        }
        {
            id: binary_metadata
            arguments: []
            success: true
            message: ''
        }
        {
            id: missing_lock
            arguments: []
            success: false
            message: 'Cannot read lux.lock'
        }
        {
            id: invalid_json
            arguments: []
            success: false
            message: 'Cannot parse lux.lock'
        }
        {
            id: tool_failure
            arguments: [test]
            success: false
            message: ''
        }
        {
            id: dependency_drift
            arguments: []
            success: false
            message: 'Run lx add or lx update'
        }
        {
            id: missing_report
            arguments: [coverage]
            success: false
            message: 'Cannot read coverage report'
        }
        {
            id: restore_failure
            arguments: [test]
            success: false
            message: 'Cannot save lux.lock'
        }
    ] {
        let work = $folder | path join $case.id
        let bin = $work | path join bin
        let proxy = $work | path join proxy
        let coverage = $proxy | path join .lux jit test_dependencies jit
        make-dirs $bin $proxy ($coverage | path join mock-luacov src) ($coverage | path join bin unwrapped)
        if $case.id != missing_lock {
            (if $case.id == invalid_json { '{broken' } else { $original }) | write-text ($proxy | path join lux.lock)
        }
        let stub = $work | path join stub.nu
        '# Simulate Lux without installing dependencies.
def main []: nothing -> nothing {
    match $env.LUX_CASE {
        success => { "rewritten" | save --force lux.lock }
        binary_metadata => {
            {dependencies: {rocks: {}, binaries: [one two]}, test_dependencies: {rocks: {}}} | to json | save --force lux.lock
        }
        tool_failure => { "rewritten" | save --force lux.lock; exit 7 }
        restore_failure => { rm lux.lock; mkdir lux.lock }
        dependency_drift => {
            {dependencies: {rocks: {new: {version: "1", hashes: {}, dependencies: []}}}} | to json | save --force lux.lock
        }
        _ => {}
    }
}
' | write-text $stub
        $'#!/bin/sh(char nl)printf "%s\n" "$@" > lux.args(char nl)exec ($nu.current-exe | to json --raw) --no-config-file ($stub | to json --raw)(char nl)' | write-text ($bin | path join lx)
        $'#!/bin/sh(char nl)exit 0(char nl)' | write-text ($coverage | path join bin unwrapped luacov)
        checked 'Fixture executable permissions' chmod +x ($bin | path join lx) ($coverage | path join bin unwrapped luacov) | ignore
        let result = with-env {PATH: ($env.PATH | prepend $bin), LUX_CASE: $case.id} {
            try { cd $work } catch {|err| fail $'Cannot enter fixture: ($err.msg)' }
            nu --no-config-file ($root | path join scripts lux.nu) ...$case.arguments | complete
        }
        assert equal ($result.exit_code == 0) $case.success $'($case.id): ($result.stderr)'
        if $case.message != '' { assert ($result.stderr | str contains $case.message) $'($case.id): ($result.stderr)' }
        if $case.id not-in [missing_lock invalid_json] {
            assert (
                (read-text ($proxy | path join lux.args) | lines)
                | any { $in == '--no-luarc' }
            ) 'Lux must not generate LuaLS configuration'
        }
        if $case.id in [success binary_metadata tool_failure missing_report] {
            assert equal (read-text ($proxy | path join lux.lock)) $original $case.id
        }
    }
}

# Run isolated setup regression tests and remove every fixture afterward.
def main []: nothing -> nothing {
    let folder = mktemp --directory --tmpdir data-proxy-setup.XXXXXXXX
    let tests = [
        {
            id: image_selection
            run: {||
                for case in [
                    {
                        id: postgres_recipe
                        files: [Containerfile.postgres]
                        force: false
                        expected: [postgres]
                    }
                    {
                        id: unrelated_file
                        files: [docs/index.md]
                        force: false
                        expected: []
                    }
                    {
                        id: obsolete_recipe
                        files: [Containerfile.pg]
                        force: false
                        expected: []
                    }
                    {
                        id: forced_build
                        files: []
                        force: true
                        expected: [sync proxy jobs postgres console]
                    }
                ] {
                    assert equal (images-changed $case.files $case.force | get id) $case.expected $case.id
                }
            }
        }
        {
            id: output_files
            run: {|| output-files $folder }
        }
        {
            id: source_files
            run: {|| source-files $folder }
        }
        {
            id: token_flags
            run: {|| token-flags $folder }
        }
        {
            id: template_files
            run: {|| template-files $folder }
        }
        {
            id: lux_files
            run: {|| lux-files $folder }
        }
    ]

    try {
        for test in $tests {
            do $test.run
            print $'PASS ($test.id)'
        }
    } finally {
        rm --recursive --force $folder
    }
}
