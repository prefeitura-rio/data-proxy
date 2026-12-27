{# Select the rows of access.audit in change order. #}
SELECT
    subject,
    attribute,
    value,
    action
FROM access.audit
ORDER BY changed_at
