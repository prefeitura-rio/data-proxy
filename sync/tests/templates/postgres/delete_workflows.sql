{# Delete the workflows with a prefix. #}
DELETE FROM {{ dbos_schema }}.workflow_status
WHERE workflow_uuid LIKE %(prefix)s || '%%'
