{# Call the cleanup procedure. #}
CALL {{ app_schema }}.cleanup_stale_objects(%(config)s::jsonb, %(schema_name)s)
