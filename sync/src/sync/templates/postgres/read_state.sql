{# Read committed state for one table from data-proxy.state. #}
SELECT state::text FROM {{ schema }}.state WHERE table_name = %(table_name)s;
