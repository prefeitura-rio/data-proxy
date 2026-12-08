{# Drop removed table views with their table function, source helpers and meta row. #}
DO $drop_relation$
DECLARE
  v_kind "char";
BEGIN
  SELECT c.relkind INTO v_kind
  FROM pg_class AS c
  INNER JOIN pg_namespace AS n ON n.oid = c.relnamespace
  WHERE n.nspname = {{ schema_name }} AND c.relname = {{ table_name }};
  IF v_kind = 'f' THEN
    DROP FOREIGN TABLE {{ schema }}.{{ view_name }};
  ELSIF v_kind = 'v' THEN
    DROP VIEW {{ schema }}.{{ view_name }};
  END IF;
END;
$drop_relation$;
DROP FUNCTION IF EXISTS {{ schema }}.{{ function_name }}();
DROP FUNCTION IF EXISTS {{ app_schema }}.{{ executor_name }}(jsonb);
DROP FUNCTION IF EXISTS {{ app_schema }}.{{ aggregator }}(jsonb);
{% for helper in source_helper_functions %}
DROP FUNCTION IF EXISTS {{ schema }}.{{ helper }}(text, text, boolean, text[], text);
DROP FUNCTION IF EXISTS {{ schema }}.{{ helper }}(text, text, text, boolean);
DROP FUNCTION IF EXISTS {{ schema }}.{{ helper }}(text, text, boolean);
DROP FUNCTION IF EXISTS {{ schema }}.{{ helper }}(text, text, text);
DROP FUNCTION IF EXISTS {{ schema }}.{{ helper }}(text, text);
{% endfor %}
DELETE FROM {{ app_schema }}.meta
WHERE schema_name = {{ schema_name }} AND table_name = {{ table_name }}
