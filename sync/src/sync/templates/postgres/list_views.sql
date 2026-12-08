{#
{
  "kind": "template",
  "description": "List PostgreSQL views in the configured schemas.",
  "inputs": {
    "schemas": "PostgreSQL schemas whose views are listed."
  }
}
#}
SELECT
    n.nspname AS table_schema,
    c.relname AS table_name
FROM pg_class AS c
INNER JOIN pg_namespace AS n ON c.relnamespace = n.oid
WHERE c.relkind IN ('v', 'f') AND n.nspname = ANY({{ schemas }})
