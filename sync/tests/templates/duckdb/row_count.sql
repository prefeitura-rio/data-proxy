{# Count the rows of one DuckLake table. #}
SELECT count(*) AS row_count FROM dl.{{ table }}
