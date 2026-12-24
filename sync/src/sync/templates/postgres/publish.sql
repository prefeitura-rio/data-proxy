{# Call the migration-owned publish operation. #}
SELECT data_proxy.publish(%(schema_name)s, %(table_name)s, %(definition)s::jsonb);
