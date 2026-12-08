{# Tell PostgREST to reload its schema, after every standby replayed the change. #}
SELECT {{ schema }}.reload_postgrest();
