{# Create one function that returns a constant. #}
CREATE FUNCTION {{ schema }}.{{ function_name }}() RETURNS integer
LANGUAGE sql AS 'SELECT 1'
