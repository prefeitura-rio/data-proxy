#!/usr/bin/env nu

# Pack or release the plugin tarball of the commit in GITHUB_SHA.
# PLUGIN_ACTION=pack builds the tarball with Nix, writes it and SHA256SUMS to PLUGIN_OUTPUT (default dist) and writes the sha256 and URL to the step outputs.
# PLUGIN_ACTION=release creates the GitHub release of the commit, or checks that an existing release holds the same checksum.

use lib.nu [checked fail write-outputs]

try {
    let action = $env.PLUGIN_ACTION?

    if $action not-in [pack release] { fail 'PLUGIN_ACTION must be pack or release' }

    let commit = $env.GITHUB_SHA
    let output = $env.PLUGIN_OUTPUT? | default dist
    let short = $commit | str substring 0..<7
    let tag = $'plugin-($short)'
    let name = $'pg_data_proxy-($short)-amd64.tar.gz'
    let sums = $output | path join SHA256SUMS

    if $action == pack {
        let tarball = checked 'Build the plugin tarball' devenv --profile plugin build outputs.pluginTarball
        | from json
        | get 'outputs.pluginTarball'
        | path join pg_data_proxy.tar.gz

        mkdir $output
        cp $tarball ($output | path join $name)

        let sha256 = open --raw ($output | path join $name) | hash sha256
        $'($sha256)  ($name)(char nl)' | save --force $sums

        {
            sha256: $sha256
            url: $'https://github.com/($env.GITHUB_REPOSITORY)/releases/download/($tag)/($name)'
        }
        | write-outputs
    } else if (gh release view $tag | complete).exit_code == 0 {
        let published = checked 'Read the published checksum' gh release download $tag --pattern SHA256SUMS --output -

        if $published != (open --raw $sums) { fail $'The release ($tag) holds a different tarball than this build' }
    } else {
        checked 'Create the plugin release' gh release create $tag --target $commit --title $'pg_data_proxy ($short)' --notes $'Plugin binary of commit ($commit). The PostgreSQL image of this commit installs this tarball.' ...(glob ($output | path join '*.tar.gz')) $sums
    }
} catch {|err| fail $'Pack or release the plugin tarball: ($err.msg)' }
