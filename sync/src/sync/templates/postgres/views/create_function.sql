{# Render the function behind a table view: check RLS, plan sources, read them. #}
{% from "postgres/views/macros.sql" import scan_body with context %}
-- noqa: disable=PRS
-- The columns of the lint context render an empty RETURNS TABLE, which is invalid.
CREATE OR REPLACE FUNCTION {{ schema }}.{{ function_name }}()
RETURNS TABLE(
{% for column in columns %}
{{ column.name }} {{ column.return_type }}{% if not loop.last %}, {% endif %}
{% endfor %}
) AS $$
{{ scan_body(false) }}
$$ LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog, {{ schema }}, pg_temp;

REVOKE ALL ON FUNCTION {{ schema }}.{{ function_name }}() FROM public;
GRANT EXECUTE ON FUNCTION {{ schema }}.{{ function_name }}() TO {{ user_role }}
