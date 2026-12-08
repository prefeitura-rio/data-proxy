{# Delete rows from a DuckLake table, all rows when no predicate is given. #}
DELETE FROM dl.{{ table }}
{% if partition_predicate %}WHERE {{ partition_predicate }}
{% endif %}
