{% from "postgres/macros.sql" import sql_literal %}
{# Render one value as a SQL string literal with the production macro. #}
{# `scripts/plugin.nu` uses the output as a value, so this file holds no SQL comment. #}
{{ sql_literal(value) }}
