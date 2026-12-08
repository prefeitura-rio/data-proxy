{# Call the cleanup_stale_objects maintenance procedure with a config JSONB variable. #}
CALL {{ schema }}.cleanup_stale_objects(:'config'::jsonb, {{ schema_argument }})
