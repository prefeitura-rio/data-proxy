{# Quote a SQL literal for the plugin regression fixtures. #}
{% macro sql_literal(value) -%}
E'{{ value | replace('\\', '\\\\') | replace("'", "''") }}'
{%- endmacro %}
