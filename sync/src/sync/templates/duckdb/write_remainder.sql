{# Copy null and out-of-range source rows to Parquet on S3. #}
{% from "duckdb/macros.sql" import parquet_options, select_projection %}
COPY (
    {{ select_projection(json_columns, interval_columns | default([])) }}
    FROM {{ source_expression }}
    WHERE
        {{ partition_column }} IS NULL
        OR {{ partition_column }} < {{ lower_bound }}
        OR {{ partition_column }} >= {{ upper_bound }}
) TO {{ parquet_path }} ({{ parquet_options() }}) -- noqa: PRS
