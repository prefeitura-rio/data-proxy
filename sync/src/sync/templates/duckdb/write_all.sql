{# Copy an entire ingestion-source table to Parquet on S3. #}
{% from "duckdb/macros.sql" import parquet_options, select_projection %}
COPY (
    {{ select_projection(json_columns) }}
    FROM {{ source_expression }}
) TO {{ parquet_path }} ({{ parquet_options() }}) -- noqa: PRS
