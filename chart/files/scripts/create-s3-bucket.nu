#!/usr/bin/env nu

# Create the configured bucket when it is absent, check the credentials on it and set the CORS rule of the notebook origins.

use std/log
use lib.nu [
    bucket-remote-env
    check-result
    endpoint-url
    fail
    verify-bucket
    wait-until
]

# Return one XML element that holds child elements.
def xml-element [tag: string, ...content: record]: nothing -> record {
    {
        tag: $tag
        attributes: {}
        content: $content
    }
}

# Return one XML element that holds a text.
def xml-text [tag: string, text: string]: nothing -> record {
    let node = {tag: null, attributes: null, content: $text}

    xml-element $tag $node
}

# Allow the notebook origins to read the files with a range request, and expose the headers that DuckDB reads.
def put-cors [bucket: string, ...origins: string]: nothing -> nothing {
    let rule = [
        ...($origins | each {|origin| xml-text AllowedOrigin $origin })
        (xml-text AllowedMethod GET)
        (xml-text AllowedMethod HEAD)
        (xml-text AllowedHeader Range)
        ...(
            [Content-Length Content-Range ETag Accept-Ranges]
            | each {|name| xml-text ExposeHeader $name }
        )
        (xml-text MaxAgeSeconds 3000)
    ]

    xml-element CORSConfiguration (xml-element CORSRule ...$rule)
    | to xml
    | curl --silent --show-error --fail --request PUT $'(endpoint-url)/($bucket)?cors' --aws-sigv4 aws:amz:us-east-1:s3 --user $'($env.S3_ACCESS_KEY):($env.S3_SECRET_KEY)' --header 'Content-Type: application/xml' --data-binary @-
    | complete
    | check-result 'S3 CORS configuration'
    | ignore
}

try {
    let bucket = $env.S3_BUCKET
    let gcs = endpoint-url | str contains googleapis.com
    let configured_origins = $env.S3_CORS_ORIGINS?
    let origins = if $configured_origins == null {
        []
    } else {
        $configured_origins | split row ',' | compact --empty
    }

    log info $'S3 bucket creation started: bucket=($bucket) endpoint=(endpoint-url)'

    with-env ({RCLONE_CONFIG: /dev/null} | merge (bucket-remote-env)) {
        wait-until $'S3 bucket ($bucket)' --timeout ($env.S3_BOOTSTRAP_TIMEOUT | into duration) --interval ($env.S3_BOOTSTRAP_RETRY | into duration) {||
            try {
                rclone mkdir $'store:($bucket)'
                verify-bucket $bucket

                if ($origins | is-not-empty) and not $gcs {
                    put-cors $bucket ...$origins
                    log info $'S3 CORS rule is set: bucket=($bucket) origins=($origins | str join ",")'
                }

                true
            } catch {|err|
                log warning $'S3 bucket is not ready: bucket=($bucket) error=($err.msg)'
                false
            }
        }
    }
} catch {|err|
    fail $'Create the S3 bucket: ($err.msg)'
}
