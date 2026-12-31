{# Load one ingestion source extension in the pg_duckdb session. #}
SELECT duckdb.raw_query({{ load_statement }});
