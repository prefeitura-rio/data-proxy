{# Describe an ingestion source table through DuckDB from PostgreSQL. #}
SELECT *
FROM duckdb.query(
    $duck$
    DESCRIBE SELECT * FROM {{ source_expression }}
    $duck$
)
