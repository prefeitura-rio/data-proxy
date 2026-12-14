{# A missing metadata row makes a managed foreign table stale. #}
SELECT
  n.nspname AS schema_name,
  c.relname AS view_name,
  CASE WHEN m.table_name IS NOT NULL THEN obj_description(c.oid, 'pg_class') END
      AS signature
FROM pg_class AS c
INNER JOIN pg_namespace AS n ON c.relnamespace = n.oid
INNER JOIN pg_foreign_table AS t ON c.oid = t.ftrelid
INNER JOIN pg_foreign_server AS s ON t.ftserver = s.oid
INNER JOIN pg_foreign_data_wrapper AS w ON s.srvfdw = w.oid
LEFT JOIN
    {{ app_schema }}.meta AS m
ON n.nspname = m.schema_name AND c.relname = m.table_name
WHERE w.fdwname = 'pg_data_proxy'
  AND n.nspname = any({{ schemas }}::text[])
