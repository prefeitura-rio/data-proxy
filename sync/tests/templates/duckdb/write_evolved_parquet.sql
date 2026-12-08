{# Write one Parquet row whose schema adds, drops, and promotes people columns. #}
COPY (
    SELECT
        1::DOUBLE AS cpf,
        true::BOOLEAN AS active,
        42::INTEGER AS score
) TO ? (FORMAT PARQUET)
