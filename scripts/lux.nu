use lib.nu [fail]

# Return the digest of the rocks in the text of a lux.lock file, without the random order of the binaries.
def lock-digest [text: string]: nothing -> string {
    let lock = try {
        $text | from json
    } catch {|err|
        fail $'Cannot parse lux.lock: ($err.msg)'
    }

    [dependencies test_dependencies]
    | each {|section|
        $lock
        | get --optional $section
        | default {rocks: {}}
        | get rocks
        | transpose id rock
        | each {|entry|
            {
                section: $section
                id: $entry.id
                version: $entry.rock.version
                constraint: $entry.rock.constraint?
                hashes: $entry.rock.hashes
                dependencies: ($entry.rock.dependencies? | default [] | sort)
            }
        }
    }
    | flatten
    | sort-by section id
    | to nuon
    | hash sha256
}

# Read the lockfile before Lux can change it.
def read-lock []: nothing -> string {
    try {
        open --raw lux.lock | decode utf-8
    } catch {|err|
        fail $'Cannot read lux.lock: ($err.msg)'
    }
}

# Save the original lockfile or report that restoration failed.
def write-lock [text: string]: nothing -> nothing {
    try {
        $text | save --force lux.lock
    } catch {|err|
        fail $'Cannot save lux.lock: ($err.msg)'
    }
}

# Install locked proxy dependencies and reject lockfile changes except binary ordering.
def main []: nothing -> nothing {
    try {
        cd proxy
    } catch {|err|
        fail $'Cannot enter proxy: ($err.msg)'
    }

    let original = read-lock
    let before = lock-digest $original

    lx --no-luarc --no-prompt true --lua-version jit sync

    if (lock-digest (read-lock)) != $before {
        fail 'Run lx add or lx update, then commit lux.lock'
    }

    write-lock $original
}

# Run commands in the proxy folder, and restore `lux.lock` afterwards, because lux rewrites the file.
def with-lock [action: closure]: nothing -> nothing {
    try {
        cd proxy
    } catch {|err|
        fail $'Cannot enter proxy: ($err.msg)'
    }

    let lock = read-lock

    try {
        do $action
    } finally {
        write-lock $lock
    }
}

# Run the unit tests of the proxy with lux.
def "main test" []: nothing -> nothing {
    with-lock {|| lx --no-luarc --lua-version jit test }
}

# Run the unit tests of the proxy with luacov and print the lines that no test runs.
def "main coverage" []: nothing -> nothing {
    with-lock {||
        lx --no-luarc --lua-version jit test -- --coverage

        let tree = pwd | path join .lux jit test_dependencies jit
        let source = glob ($tree | path join '*luacov*' src) | first
        with-env {LUA_PATH: $'($source)/?.lua;($source)/?/init.lua;;'} {
            ^($tree | path join bin unwrapped luacov)
        }

        let report = try {
            open --raw luacov.report.out | decode utf-8
        } catch {|err|
            fail $'Cannot read coverage report: ($err.msg)'
        }

        $report
        | lines
        | skip until {|line| $line | str starts-with Summary }
        | each {|line| $line | str replace --regex '^.*/src/proxy/' proxy/ }
        | to text
        | print
    }
}
