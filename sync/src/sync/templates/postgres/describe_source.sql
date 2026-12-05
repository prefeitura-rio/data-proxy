{#
{
  "kind": "template",
  "description": "Describe an ingestion source table through DuckDB from PostgreSQL.",
  "inputs": {
    "source": "Source-generated DuckDB FROM expression.",
    "dollar_tag": "Tag of the dollar quotes, which no value of the mapping holds."
  }
}
#}
SELECT *
FROM duckdb.query(
    ${{ dollar_tag }}$
    DESCRIBE SELECT * FROM {{ source }}
    ${{ dollar_tag }}$
)
