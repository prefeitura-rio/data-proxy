{# Attach one DuckLake catalog for writing. #}
-- noqa: disable=PRS
-- The SQLFluff DuckDB dialect can't parse this statement.
ATTACH {{ catalog_uri }} AS dl (
    DATA_PATH {{ data_path }},
    DATA_INLINING_ROW_LIMIT 0,
    DUCKLAKE_VERSION '1.1',
    AUTOMATIC_MIGRATION true,{% if metadata_schema is defined %}
    METADATA_SCHEMA {{ metadata_schema }},{% endif %}
    BUSY_TIMEOUT 5000{% if encrypted %},
    ENCRYPTED{% endif %}
)
