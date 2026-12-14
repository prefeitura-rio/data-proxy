{# Drop a managed foreign table without removing unrelated views or native tables. #}
DROP FOREIGN TABLE IF EXISTS {{ schema }}.{{ view_name }};
DELETE FROM {{ app_schema }}.meta
WHERE schema_name = {{ schema_name }} AND table_name = {{ table_name }}
