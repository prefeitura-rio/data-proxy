{# Persist the DuckLake S3 and catalog reader credentials for new pg_duckdb sessions. #}
-- noqa: disable=LT05
-- With extension auto-load off, the secret types of these extensions do not exist until the extensions load.
SELECT duckdb.raw_query('LOAD httpfs; LOAD postgres_scanner; LOAD ducklake');
SELECT duckdb.raw_query(
    format(
        'CREATE OR REPLACE PERSISTENT SECRET s3 (TYPE S3, KEY_ID %L, SECRET %L, ENDPOINT %L, URL_STYLE ''path'', USE_SSL %s, REGION ''us-east-1'')',
        '{{ s3_key_id }}',
        '{{ s3_secret_key }}',
        '{{ s3_endpoint }}',
        '{{ s3_use_ssl }}'
    )
);
SELECT duckdb.raw_query(
    format(
        'CREATE OR REPLACE PERSISTENT SECRET ducklake_catalog_pg (TYPE postgres, HOST ''localhost'', PORT %s, DATABASE ''ducklake'', USER ''duckdb'', PASSWORD %L)',
        '{{ catalog_port | default(5432) }}',
        '{{ duckdb_password }}'
    )
);
SELECT duckdb.raw_query(
    'CREATE OR REPLACE PERSISTENT SECRET ducklake_catalog (TYPE ducklake, METADATA_PATH '''', METADATA_PARAMETERS MAP {''TYPE'': ''postgres'', ''SECRET'': ''ducklake_catalog_pg''})'
)
