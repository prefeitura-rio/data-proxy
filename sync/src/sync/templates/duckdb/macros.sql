{# Convert nested columns to JSON and intervals to text before Parquet discards signed values or microseconds. #}
{% macro select_projection(json_columns, interval_columns=[]) -%}
SELECT *{% if json_columns or interval_columns %} REPLACE ({% for column in json_columns %}to_json({{ column }}) AS {{ column }}{% if not loop.last or interval_columns %}, {% endif %}{% endfor %}{% for column in interval_columns %}CAST({{ column }} AS VARCHAR) AS {{ column }}{% if not loop.last %}, {% endif %}{% endfor %}){% endif %}
{%- endmacro %}

{#
A row group is in memory while DuckDB writes it. The default of 122880 rows needs more than 2 GB for a table with wide JSON columns. A smaller row group keeps the memory of a dump near 1 GB.
#}

{#
{
  "kind": "macro",
  "name": "duckdb.parquet_options",
  "description": "Render the options of the Parquet files that a dump writes: a row group of 10000 rows, and RETURN_STATS so that the COPY returns the rows and the size of each file.",
  "inputs": {},
  "returns": "The options of a COPY to Parquet."
}
#}
{% macro parquet_options() -%}
FORMAT PARQUET, ROW_GROUP_SIZE 10000, RETURN_STATS
{%- endmacro %}
