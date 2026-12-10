{# Create an API foreign table with private scan and aggregate readers. #}
CREATE SERVER IF NOT EXISTS data_proxy FOREIGN DATA WRAPPER pg_data_proxy;
CREATE FOREIGN TABLE {{ schema }}.{{ view_name }} (
{% for column in declarations %}
  {{ column }}{% if not loop.last %},{% endif %}
{% endfor %}
) SERVER data_proxy OPTIONS (
  read_function {{ scan_reader }},
  aggregate_function {{ aggregate_reader }},
  ordering '{{ pushdown }}',
  aggregation '{{ pushdown }}',
{% if unique_key is defined and unique_key != "" %}
  unique_key {{ unique_key }},
{% endif %}
  rows '1000'
);
