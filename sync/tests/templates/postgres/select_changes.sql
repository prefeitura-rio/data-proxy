{# Count the changed rows per snapshot and change type. #}
SELECT change_snapshot_id, change_type, count(*) AS row_count
FROM {{ schema }}.changes('people', %(start_snapshot)s, %(end_snapshot)s)
GROUP BY change_snapshot_id, change_type
ORDER BY change_snapshot_id
