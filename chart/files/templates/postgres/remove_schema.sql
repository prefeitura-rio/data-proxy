{# Remove a schema that the console no longer lists, with the state the engine kept. #}
{#
The drop takes the views and the functions with it.
The delete takes the grants of access.policy with it, those on the schema and those on its tables.
The access log keeps its rows.
Run it again without an error.
#}
DELETE FROM {{ app_schema }}.state
WHERE split_part(table_name, '.', 3) IN (
    SELECT viewname FROM pg_views
    WHERE schemaname = {{ schema_name }}
);

DELETE FROM {{ app_schema }}.errors
WHERE split_part(fields ->> 'table', '.', 3) IN (
    SELECT viewname FROM pg_views
    WHERE schemaname = {{ schema_name }}
);

DELETE FROM {{ app_schema }}.scope
WHERE schema_name = {{ schema_name }};

DELETE FROM access.policy
WHERE scope <@ text2ltree(replace({{ schema_name }}, '__', '.'));

DROP SCHEMA IF EXISTS {{ schema }} CASCADE
