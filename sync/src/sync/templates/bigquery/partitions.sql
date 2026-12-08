{# Query BigQuery physical partition metadata. #}
SELECT
    partition_id,
    MAX(last_modified_time) AS last_modified_time,
    SUM(CAST(total_logical_bytes AS INT64)) AS logical_bytes
FROM `{{ bigquery_project }}.{{ bigquery_dataset }}.INFORMATION_SCHEMA.PARTITIONS`
WHERE table_name = @table_name
GROUP BY partition_id
