{# Describe an ingestion source table schema through DuckDB. #}
-- noqa: PRS
DESCRIBE SELECT * FROM {{ source_expression }}
