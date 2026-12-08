{# List the tables of the attached DuckLake catalog. #}
SELECT table_name
FROM duckdb_tables()
WHERE database_name = 'dl'
