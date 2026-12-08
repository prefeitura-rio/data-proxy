{# Render a read-only DuckLake current-snapshot function. #}
{% from "postgres/macros.sql" import ducklake_attach %}
CREATE OR REPLACE FUNCTION {{ schema }}.{{ function_name }}()
RETURNS bigint AS $$
BEGIN
  -- Project token boundary.
  IF NOT rbac.mine({{ schema_literal }}) THEN RETURN NULL; END IF;
{{ ducklake_attach(metadata_schema, data_path) }}

  RETURN (
    SELECT r['id']::bigint
    FROM duckdb.query('SELECT id FROM "dl_{{ metadata_schema }}".current_snapshot()') r
  );
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog, {{ schema }}, pg_temp;

GRANT EXECUTE ON FUNCTION {{ schema }}.{{ function_name }}() TO {{ user_role }};
