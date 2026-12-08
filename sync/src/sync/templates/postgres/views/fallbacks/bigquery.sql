{# Render the private helper that prepares a fallback source view. #}
{% from "postgres/macros.sql" import column_projection %}
CREATE OR REPLACE FUNCTION {{ schema }}.{{ function_name }}(p_where text, p_arg text)
RETURNS void AS $$
BEGIN
  PERFORM duckdb.raw_query(
    '{{ load_statement }}; CREATE OR REPLACE VIEW {{ duckdb_view }} AS ' ||
    'SELECT {{ column_projection(columns) }} ' ||
    'FROM {{ source_expression }} ' || {{ app_schema }}.and_where(p_where, p_arg)
  );
END;
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog, {{ schema }}, pg_temp;

REVOKE ALL ON FUNCTION {{ schema }}.{{ function_name }}(text, text) FROM public
