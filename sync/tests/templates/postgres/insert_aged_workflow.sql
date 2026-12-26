{# Insert one DBOS workflow with a status and a last update time. #}
INSERT INTO {{ dbos_schema }}.workflow_status (
    workflow_uuid, status, updated_at
) VALUES (
    %(workflow_uuid)s, %(status)s, %(updated_at)s
)
