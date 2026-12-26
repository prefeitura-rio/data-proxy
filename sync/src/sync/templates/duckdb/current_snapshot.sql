{# Return the current snapshot ID of the attached DuckLake catalog. #}
SELECT id
FROM dl.current_snapshot()
