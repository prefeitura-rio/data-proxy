{#
{
  "kind": "template",
  "description": "Render a read-only DuckLake current-snapshot function.",
  "inputs": {
    "schema": "PostgreSQL schema that owns the function.",
    "schema_literal": "SQL literal of the schema for the token project check.",
    "function": "PostgreSQL function being created or called.",
    "metadata_schema": "Schema of the catalog database that holds the DuckLake tables.",
    "data_path": "S3 data path for the DuckLake attachment.",
    "user_role": "Role allowed to execute the function.",
    "dollar_tag": "Tag of the dollar quotes, which no value of the mapping holds."
  }
}
#}
{% from "postgres/macros.sql" import ducklake_attach %}
CREATE OR REPLACE FUNCTION {{ schema }}.{{ function }}()
RETURNS bigint AS ${{ dollar_tag }}$
BEGIN
  -- Project token boundary.
  IF NOT rbac.mine({{ schema_literal }}) THEN RETURN NULL; END IF;
{{ ducklake_attach(metadata_schema, data_path) }}

  RETURN (
    SELECT r['id']::bigint
    FROM duckdb.query('SELECT id FROM "dl_{{ metadata_schema }}".current_snapshot()') r
  );
END;
${{ dollar_tag }}$ LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog, {{ schema }}, pg_temp;

GRANT EXECUTE ON FUNCTION {{ schema }}.{{ function }}() TO {{ user_role }};
