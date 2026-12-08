{# Call the procedure access.prune_log with the retention psql variable. #}
CALL access.prune_log(:'retention'::interval)
