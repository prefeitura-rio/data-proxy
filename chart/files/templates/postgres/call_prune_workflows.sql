{# Call the prune_workflows procedure with a retention psql variable. #}
CALL {{ schema }}.prune_workflows(:'retention'::interval)
