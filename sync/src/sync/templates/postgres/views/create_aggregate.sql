{# Render the trusted aggregate reader with a fixed text-array carrier. #}
{% from "postgres/views/macros.sql" import scan_body with context %}
CREATE OR REPLACE FUNCTION {{ app_schema }}.{{ function_name }}(request jsonb)
RETURNS TABLE (result text[]) AS $$
{{ scan_body(true, true) }}
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog, {{ app_schema }}, pg_temp;
REVOKE ALL ON FUNCTION {{ app_schema }}.{{ function_name }}(jsonb) FROM public;
GRANT EXECUTE ON FUNCTION {{ app_schema }}.{{ function_name }}(jsonb) TO {{ user_role }}
