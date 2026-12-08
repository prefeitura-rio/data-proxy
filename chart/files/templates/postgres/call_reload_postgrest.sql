{# Tell PostgREST to reload its schema and settings after every standby replays. #}
SELECT {{ schema }}.reload_postgrest()
