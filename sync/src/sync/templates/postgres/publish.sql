SELECT {{ app_schema }}.publish(
  {{ schema_name }}, {{ table_name }}, {{ definition }}::jsonb
)
