#!/usr/bin/env nu

# Create the local TLS certificate, the CA bundle and the credentials of the BigQuery emulator.

const HOSTS = [
    localhost
    bigquery.googleapis.com
    bigquerystorage.googleapis.com
    oauth2.googleapis.com
]

const ALTERNATIVE_NAMES = 'subjectAltName=DNS:localhost,IP:127.0.0.1,DNS:bigquery.googleapis.com,DNS:bigquerystorage.googleapis.com,DNS:bigquerystorage.mtls.googleapis.com,DNS:oauth2.googleapis.com'
const ONE_DAY = 86400

# Return true when the key exists, the certificate names every host and the certificate lasts one more day.
def certificate-is-current []: nothing -> bool {
    try {
        if (ls $env.KEY | get size | first) == 0b { return false }

        let names_match = $HOSTS | all {|host|
            (openssl verify -CAfile $env.CERTIFICATE -verify_hostname $host $env.CERTIFICATE | complete).exit_code == 0
        }

        $names_match and (
            (
                openssl x509 -checkend $ONE_DAY -noout -in $env.CERTIFICATE
                | complete
            ).exit_code == 0
        )
    } catch {
        false
    }
}

try {
    mkdir $env.STATE_DIR
    chmod 700 $env.STATE_DIR

    if not (certificate-is-current) {
        (
            openssl req -x509 -newkey rsa:2048 -nodes -keyout $env.KEY -out $env.CERTIFICATE -days 3650 -subj /CN=localhost -addext $ALTERNATIVE_NAMES
        )

        chmod 600 $env.KEY
    }

    [
        (open --raw $env.SYSTEM_CA_BUNDLE)
        (open --raw $env.CERTIFICATE)
    ] | str join | save --force --raw $env.BUNDLE

    let account_key = $env.STATE_DIR | path join service-account.pem

    if not ($account_key | path exists) {
        openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:2048 -out $account_key
        chmod 600 $account_key
    }

    {
        type: service_account
        project_id: test
        private_key_id: emulator
        private_key: (open --raw $account_key | decode utf-8)
        client_email: emulator@test.iam.gserviceaccount.com
        client_id: "123456789"
        token_uri: "https://oauth2.googleapis.com/token"
    } | to json | save --force ($env.STATE_DIR | path join key.json)
    chmod 600 ($env.STATE_DIR | path join key.json)
} catch {|err|
    print --stderr $'Cannot create the BigQuery TLS files: ($err.msg)'
    exit 1
}
