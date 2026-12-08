{#
{
  "kind": "template",
  "description": "Drop removed table views, their table function, their source helpers, and the row of meta.",
  "inputs": {
    "schema": "PostgreSQL schema that owns the objects.",
    "view": "View to remove.",
    "function": "Table function to remove.",
    "executor": "Private internal scan function to remove.",
    "aggregator": "Private aggregate function to remove.",
    "helpers": "List of source helper functions to remove.",
    "app_schema": "PostgreSQL schema that holds meta.",
    "schema_name": "SQL literal of the schema name.",
    "table_name": "SQL literal of the table name."
  }
}
#}
DO $drop_relation$
DECLARE
  v_kind "char";
BEGIN
  SELECT c.relkind INTO v_kind
  FROM pg_class AS c
  INNER JOIN pg_namespace AS n ON n.oid = c.relnamespace
  WHERE n.nspname = {{ schema_name }} AND c.relname = {{ table_name }};
  IF v_kind = 'f' THEN
    DROP FOREIGN TABLE {{ schema }}.{{ view }};
  ELSIF v_kind = 'v' THEN
    DROP VIEW {{ schema }}.{{ view }};
  END IF;
END;
$drop_relation$;
DROP FUNCTION IF EXISTS {{ schema }}.{{ function }}();
DROP FUNCTION IF EXISTS {{ app_schema }}.{{ executor }}(jsonb);
DROP FUNCTION IF EXISTS {{ app_schema }}.{{ aggregator }}(jsonb);
{% for helper in helpers %}
DROP FUNCTION IF EXISTS {{ schema }}.{{ helper }}(text, text, boolean, text[], text);
DROP FUNCTION IF EXISTS {{ schema }}.{{ helper }}(text, text, text, boolean);
DROP FUNCTION IF EXISTS {{ schema }}.{{ helper }}(text, text, boolean);
DROP FUNCTION IF EXISTS {{ schema }}.{{ helper }}(text, text, text);
DROP FUNCTION IF EXISTS {{ schema }}.{{ helper }}(text, text);
{% endfor %}
DELETE FROM {{ app_schema }}.meta
WHERE schema_name = {{ schema_name }} AND table_name = {{ table_name }}
