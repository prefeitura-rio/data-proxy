{# Create one table with text columns. #}
CREATE TABLE {{ schema }}.{{ table }} (
{% for column in columns %}
    {{ column }} text{% if not loop.last %},{% endif %}

{% endfor %}
)
