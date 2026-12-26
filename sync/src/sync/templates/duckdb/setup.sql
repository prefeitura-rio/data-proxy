{# Load DuckDB extensions and create the S3 access secret. #}
-- noqa: PRS
LOAD httpfs;
LOAD ducklake;
{% for extension in source_extensions | default([]) %}
LOAD {{ extension }};
{% endfor %}
LOAD postgres_scanner;
CREATE SECRET (
    TYPE s3,
    KEY_ID {{ s3_key_id }},
    SECRET {{ s3_secret_key }},
    ENDPOINT {{ s3_endpoint }},
    URL_STYLE 'path',
    USE_SSL {{ s3_use_ssl }},
    REGION 'us-east-1'
)
