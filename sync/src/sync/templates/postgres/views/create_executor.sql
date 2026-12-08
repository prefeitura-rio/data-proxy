{# Render a private typed scan executor that authorizes each call. #}
{% from "postgres/views/macros.sql" import scan_body with context %}
-- noqa: disable=PRS
-- The columns of the lint context render an empty RETURNS TABLE, which is invalid.
-- Execute only the internal scan contract under the current request authorization.
CREATE OR REPLACE FUNCTION {{ app_schema }}.{{ function_name }}(request jsonb)
RETURNS TABLE(
{% for column in columns %}
{{ column.name }} {{ column.return_type }}{% if not loop.last %}, {% endif %}
{% endfor %}
) AS $$
{{ scan_body(true) }}
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog, {{ app_schema }}, pg_temp;

REVOKE ALL ON FUNCTION {{ app_schema }}.{{ function_name }}(jsonb) FROM public;
GRANT EXECUTE ON FUNCTION {{ app_schema }}.{{ function_name }}(jsonb) TO {{ user_role }}
