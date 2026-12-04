#!/usr/bin/env nu

# Prepare an isolated signing keyring and provider release notes.

use lib.nu [checked fail]

try {
    let tag = $env.PROVIDER_TAG

    let home = $env.RUNNER_TEMP | path join data-proxy-provider-gnupg

    mkdir $home

    checked 'Protect signing keyring' chmod 700 $home | ignore

    $env.GNUPGHOME = $home

    $env.GPG_PRIVATE_KEY | checked 'Import provider signing key' gpg --batch --quiet --import | ignore

    let fingerprint = (checked
        'Read signing fingerprint'
        gpg
        --batch
        --with-colons
        --list-secret-keys
    ) | lines | parse --regex '^fpr:+(?<fingerprint>[0-9A-F]+):$' | first | get fingerprint

    let section = open --raw provider/CHANGELOG.md | lines | skip until {|line| ($line | str starts-with $'## ($tag) - ') }

    if ($section | is-empty) { fail $'The committed changelog has no section for ($tag)' }

    mkdir packaged

    $section | skip 1 | take until {|line| $line =~ '^## |^- - -$' } | prepend ($section | first) | str join (char nl) | str trim --right | append "" | str join (char nl) | save --force packaged/provider-notes.md
    [$'GNUPGHOME=($home)' $'GPG_FINGERPRINT=($fingerprint)'] | append "" | str join (char nl) | save --append $env.GITHUB_ENV
} catch {|err|
    fail $'Prepare an isolated signing keyring and provider release notes: ($err.msg)'
}
