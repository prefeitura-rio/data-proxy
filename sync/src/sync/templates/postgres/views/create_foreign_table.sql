{#
{
  "kind": "template",
  "description": "Create an API foreign table with private scan and aggregate readers.",
  "inputs": {
    "schema": "SQL-safe data schema identifier.",
    "view": "SQL-safe foreign table identifier.",
    "declarations": "SQL-safe column declarations.",
    "reader": "SQL literal of the qualified private scan reader.",
    "aggregate_reader": "SQL literal of the qualified private aggregate reader.",
    "pushdown": "Boolean option value for single-source ordering and aggregation."
  }
}
#}
CREATE SERVER IF NOT EXISTS data_proxy FOREIGN DATA WRAPPER pg_data_proxy;
CREATE FOREIGN TABLE {{ schema }}.{{ view }} (
{% for column in declarations %}
  {{ column }}{% if not loop.last %},{% endif %}
{% endfor %}
) SERVER data_proxy OPTIONS (
  read_function {{ reader }},
  aggregate_function {{ aggregate_reader }},
  ordering '{{ pushdown }}',
  aggregation '{{ pushdown }}',
  rows '1000'
);
