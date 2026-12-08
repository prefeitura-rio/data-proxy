{#
{
  "kind": "template",
  "description": "Render a private typed scan executor that authorizes each call and ignores legacy filter headers.",
  "inputs": {
    "schema": "Data schema that owns the source helpers and snapshot function.",
    "schema_literal": "SQL literal of the schema name, for the schemas claim check.",
    "scope_path": "SQL literal of the ltree path of the table, for the grants of access.policy.",
    "app_schema": "PostgreSQL schema that holds the routing functions.",
    "function": "Private typed executor name inside app_schema.",
    "dl_function": "Private DuckLake helper function.",
    "duckdb_view": "DuckDB view name prepared by the DuckLake helper.",
    "filter_columns": "SQL literal JSON object of source column names and safe predicate types.",
    "columns": "Structured SQL-safe column metadata. A column with sortable set has a type that DuckDB and PostgreSQL sort the same way.",
    "claim_setting": "SQL literal of the PostgreSQL session setting containing the current claim.",
    "rls_mappings": "SQL literal of the JSON list of unit mappings that rls_where reads.",
    "source_table": "SQL literal name of the source table, as stored in state.",
    "fallbacks": "Ordered list of {name, function, view} records for configured fallback sources.",
    "user_role": "Role that reads the table view and so must run this function."
  }
}
#}
{% from "postgres/views/macros.sql" import scan_body with context %}
-- noqa: disable=PRS
-- The columns of the lint context render an empty RETURNS TABLE, which is invalid.
-- Execute only the internal scan contract under the current request authorization.
CREATE OR REPLACE FUNCTION {{ app_schema }}.{{ function }}(request jsonb)
RETURNS TABLE(
{% for column in columns %}
{{ column.name }} {{ column.return_type }}{% if not loop.last %}, {% endif %}
{% endfor %}
) AS $$
{{ scan_body(true) }}
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog, {{ app_schema }}, pg_temp;

REVOKE ALL ON FUNCTION {{ app_schema }}.{{ function }}(jsonb) FROM public;
GRANT EXECUTE ON FUNCTION {{ app_schema }}.{{ function }}(jsonb) TO {{ user_role }}
