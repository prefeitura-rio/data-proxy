{# Select the source plan of one table. #}
SELECT name, use, arg
FROM {{ app_schema }}.plan_sources(%(table_name)s, %(fallbacks)s, %(pinned)s)
