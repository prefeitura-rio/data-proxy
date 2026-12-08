{# Call DBOS orphaned-workflow recovery with live executor IDs. #}
CALL {{ schema }}.recover_orphaned_workflows(
    {{ live_executor_ids }}::jsonb,
    {{ grace_seconds }}::integer * interval '1 second'
);
