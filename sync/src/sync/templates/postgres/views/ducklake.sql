{# Render the private helper that prepares a DuckLake view at a snapshot. #}
{% from "postgres/macros.sql" import ducklake_attach, sql_array %}
CREATE OR REPLACE FUNCTION {{ schema }}.{{ function_name }}(
  p_where text, p_arg text, p_validate_snapshot boolean, p_columns text[], p_tail text
)
RETURNS void AS $$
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
    'FROM {{ source_expression }} AT (VERSION => ' || v_snapshot || ') ' ||
    coalesce(p_where, '') || ' ' ||
    coalesce(p_tail, '')
  );
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog, {{ schema }}, pg_temp;

REVOKE ALL ON FUNCTION {{ schema }}.{{ function_name }}(
  text, text, boolean, text[], text
) FROM public
