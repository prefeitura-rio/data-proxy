#!/usr/bin/env nu

export use ../../../scripts/lib.nu [checked fail]

# Read a stable provider version, or return null for an unrelated or invalid tag.
# nu-lint-ignore: missing_output_type
export def provider-version [tag: string]: any -> any {
    try {
        $tag
        | parse '{prefix}v{version}'
        | where prefix in ['' terraform-]
        | get 0.version
        | into semver
        | if $in.pre == '' and $in.build == '' { $in } else { null }
    } catch { null }
}

# Sign provider checksums with the imported release key and keep the passphrase off the command line.
export def sign-provider-checksums [manifest: path]: nothing -> nothing {
    $env.GPG_PASSPHRASE | checked 'Sign provider checksums' gpg --batch --yes --pinentry-mode loopback --passphrase-fd 0 --local-user $env.GPG_FINGERPRINT --output $'($manifest).sig' --detach-sign $manifest | ignore
}

# List the published stable provider releases with their semantic version, and reject duplicate versions.
export def published-provider-releases []: nothing -> table {
    let releases = try {
        checked 'Read published provider releases' gh api --paginate --slurp $'repos/($env.GITHUB_REPOSITORY)/releases'
        | from json
        | flatten
        | where not $it.draft and not $it.prerelease
        | each {|release|
            let version = provider-version $release.tag_name

            if ($version | is-not-empty) { $release | insert version $version }
        }
        | compact
    } catch {|err|
        fail $'Read published provider versions for ($env.GITHUB_REPOSITORY): ($err.msg)'
    }

    if ($releases | group-by version | values | any {|group| ($group | length) > 1 }) { fail 'Multiple provider releases contain the same semantic version' }

    $releases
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

# Read the repository, owner, registry, user and token of the chart registry from the CI or GitHub environment.
export def registry-context []: nothing -> record {
    let repository = $env.CI_REPOSITORY? | default ($env.GITHUB_REPOSITORY?)

    if ($repository | is-empty) { fail 'The repository is required' }

    let owner = $repository | parse '{owner}/{repository}' | get --optional 0.owner

    if ($owner | is-empty) { fail 'The repository must have an owner and name' }

    {
        repository: $repository
        owner: $owner
        registry: ($env.CI_REGISTRY? | default ghcr.io)
        user: ($env.CI_REGISTRY_USER? | default ($env.GITHUB_ACTOR?))
        token: ($env.CI_REGISTRY_TOKEN? | default ($env.GITHUB_TOKEN?))
    }
}

# Write a record as key=value lines to the step output file, or print it when no file is set.
@example "Print step outputs" { {skip: 'true'} | write-outputs }
export def write-outputs []: record -> nothing {
    let outputs = $in
    let destination = $env.CI_OUTPUT_FILE? | default ($env.GITHUB_OUTPUT?)

    try {
        $outputs
        | items {|name, value| $'($name)=($value)' }
        | append ''
        | str join (char nl)
        | if ($destination | is-empty) { print --no-newline } else { save --append $destination }
    } catch {|err| fail $'Write the step outputs: ($err.msg)' }
}
