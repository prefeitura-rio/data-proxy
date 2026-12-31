# Resolve mounted credential paths for the DuckDB connection registry.
export def connections []: record -> record {
    $in | transpose name config | reduce --fold {} {|entry, result|
        let config = $entry.config
        let credentials: record = $config.credentials? | default {}
        if ($credentials | columns | any {|key| $key != existingSecret }) {
            error make {msg: $'Unsupported credential fields for connection ($entry.name)'}
        }
        let directory = $config.credentialsDirectory? | default (
            if ($credentials.existingSecret? | is-not-empty) {
                $'/sources/($entry.name)'
            } else {
                null
            }
        )
        $result | insert $entry.name ($config | reject --optional credentials | upsert credentialsDirectory $directory)
    }
}
