{#
{
  "kind": "template",
  "description": "Render the trusted aggregate reader with a fixed text-array carrier.",
  "inputs": {
    "app_schema": "Private executor schema identifier.",
    "function": "Aggregate reader identifier.",
    "schema": "Source schema identifier.",
    "schema_literal": "Quoted source schema name.",
    "scope_path": "Quoted policy scope.",
    "filter_columns": "Quoted trusted source capability map.",
    "claim_setting": "Quoted subject setting name.",
    "rls_mappings": "Quoted row-policy mappings.",
    "source_table": "Quoted fixed source identity.",
    "dl_function": "DuckLake preparation function identifier.",
    "duckdb_view": "Prepared DuckDB source view.",
    "fallbacks": "Configured fallback source records.",
    "user_role": "Request-role baseline identifier."
  }
}
#}
{% from "postgres/views/macros.sql" import scan_body with context %}
CREATE OR REPLACE FUNCTION {{ app_schema }}.{{ function }}(request jsonb)
RETURNS TABLE (result text[]) AS $$
{{ scan_body(true, true) }}
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog, {{ app_schema }}, pg_temp;
REVOKE ALL ON FUNCTION {{ app_schema }}.{{ function }}(jsonb) FROM public;
GRANT EXECUTE ON FUNCTION {{ app_schema }}.{{ function }}(jsonb) TO {{ user_role }}
