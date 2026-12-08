{# Set the schemas that PostgREST serves, as a setting of the serving login. #}
ALTER ROLE {{ serving_role }} SET pgrst.db_schemas = {{ db_schemas }}
