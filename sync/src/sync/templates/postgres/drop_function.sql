{# Drop one managed PostgreSQL function. #}
DROP FUNCTION IF EXISTS {{ schema }}.{{ function_name }}{{ arguments }};
