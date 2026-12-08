{# Create a PostgreSQL view that wraps a query function with column projection. #}
-- noqa: disable=LT05
CREATE OR REPLACE VIEW {{ schema }}.{{ view_name }} AS
SELECT
{% for column in columns %}
  {{ column }}{% if not loop.last %},{% endif %}
{% endfor %}
FROM {{ schema }}.{{ function_name }}()
