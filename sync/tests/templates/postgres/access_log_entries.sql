{# Select the rows of access.audit in change order. #}
SELECT
    subject,
    unit_type,
    unit_id,
    action
FROM access.audit
ORDER BY changed_at
