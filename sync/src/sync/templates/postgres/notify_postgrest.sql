{# Tell PostgREST to reload its schema, after every standby replayed the change. #}
SELECT postgrest.reload();
