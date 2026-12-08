{# Forget the schemas that PostgREST serves so that its environment setting applies. #}
ALTER ROLE {{ serving_role }} RESET pgrst.db_schemas
