{# List managed view definition signatures in PostgreSQL schemas. #}
SELECT
  n.nspname AS schema_name,
  c.relname AS view_name,
  obj_description(c.oid, 'pg_class') AS signature
FROM pg_class AS c
INNER JOIN pg_namespace AS n ON c.relnamespace = n.oid
WHERE c.relkind = 'f'
  AND n.nspname = any({{ schemas }}::text[])
