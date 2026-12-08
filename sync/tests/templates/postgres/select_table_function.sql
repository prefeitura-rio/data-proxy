{# Select the rows of the stub table function. #}
SELECT
    source,
    arg1,
    arg2
FROM {{ schema }}.t_fn()
ORDER BY source
