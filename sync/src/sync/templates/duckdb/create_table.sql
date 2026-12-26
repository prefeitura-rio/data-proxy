{# Create a DuckLake table from a scratch Parquet schema. #}
-- noqa: disable=PRS,AM04
-- The SQLFluff DuckDB dialect can't parse this statement.
CREATE TABLE IF NOT EXISTS dl.{{ table }} AS
SELECT * FROM read_parquet(?)
LIMIT 0
