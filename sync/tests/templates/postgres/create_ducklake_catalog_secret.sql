{# Create the pg_duckdb secrets that point the DuckLake attachment at the catalog. #}
-- noqa: disable=LT05
SELECT duckdb.raw_query(
    'CREATE OR REPLACE PERSISTENT SECRET ducklake_catalog_pg ('
    || 'TYPE postgres, HOST ''{{ catalog_host }}'', PORT {{ catalog_port }}, DATABASE ''{{ catalog_database }}'', '
    || 'USER ''{{ catalog_user }}'', PASSWORD ''{{ catalog_password }}'')'
);
SELECT duckdb.raw_query(
    'CREATE OR REPLACE PERSISTENT SECRET ducklake_catalog ('
    || 'TYPE ducklake, METADATA_PATH '''', '
    || 'METADATA_PARAMETERS MAP {''TYPE'': ''postgres'', ''SECRET'': ''ducklake_catalog_pg''})'
)
