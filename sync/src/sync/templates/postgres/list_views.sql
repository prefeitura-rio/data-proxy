{# List only foreign tables that the plugin manages in the configured schemas. #}
SELECT
    n.nspname AS table_schema,
    c.relname AS table_name
FROM pg_class AS c
INNER JOIN pg_namespace AS n ON c.relnamespace = n.oid
INNER JOIN pg_foreign_table AS t ON c.oid = t.ftrelid
INNER JOIN pg_foreign_server AS s ON t.ftserver = s.oid
INNER JOIN pg_foreign_data_wrapper AS w ON s.srvfdw = w.oid
WHERE w.fdwname = 'pg_data_proxy' AND n.nspname = ANY({{ schemas }})
