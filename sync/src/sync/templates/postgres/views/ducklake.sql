{#
{
  "kind": "template",
  "description": "Render the private helper that prepares a DuckLake view at a snapshot. The view has only the columns that the request reads, and the ORDER BY with the LIMIT that the request allows.",
  "inputs": {
    "schema": "PostgreSQL schema that owns the target objects.",
    "app_schema": "PostgreSQL schema that holds the routing functions.",
    "function": "PostgreSQL function being created.",
    "duckdb_view": "DuckDB intermediate view name.",
    "source": "FROM clause body, e.g. \"dl_<schema>\".table.",
    "metadata_schema": "Schema of the catalog database that holds the DuckLake tables.",
    "data_path": "S3 data path for the DuckLake attachment.",
    "dollar_tag": "Tag of the dollar quotes, which no value of the mapping holds."
  }
}
#}
{% from "postgres/macros.sql" import ducklake_attach, sql_array %}
CREATE OR REPLACE FUNCTION {{ schema }}.{{ function }}(
  p_where text, p_arg text, p_validate_snapshot boolean, p_columns text[], p_tail text
)
RETURNS void AS ${{ dollar_tag }}$
DECLARE
  v_snapshot bigint;
BEGIN
{{ ducklake_attach(metadata_schema, data_path) }}

  v_snapshot := p_arg::bigint;

  IF p_validate_snapshot THEN
    PERFORM {{ app_schema }}.assert_snapshot_exists(v_snapshot, '{{ metadata_schema }}');
  END IF;

  PERFORM duckdb.raw_query(
    'CREATE OR REPLACE VIEW {{ duckdb_view }} AS ' ||
    'SELECT ' || {{ app_schema }}.project_columns(
      {{ sql_array(columns | map(attribute='key')) }},
      p_columns
    ) || ' ' ||
    'FROM {{ source }} AT (VERSION => ' || v_snapshot || ') ' ||
    coalesce(p_where, '') || ' ' ||
    coalesce(p_tail, '')
  );
END;
${{ dollar_tag }}$ LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog, {{ schema }}, pg_temp;

REVOKE ALL ON FUNCTION {{ schema }}.{{ function }}(
  text, text, boolean, text[], text
) FROM public
