{# Select the rows of the stub scan executor. #}
SELECT
    source,
    arg1,
    arg2
FROM {{ app_schema }}.t_fn('{"version": 4, "operation": "scan"}'::jsonb)
ORDER BY source
