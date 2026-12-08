-- Prepare a one-million-row reader. Diagnostic only. The runner measures the backend from outside.
\set ON_ERROR_STOP on
SET client_min_messages = warning;
CREATE EXTENSION pg_duckdb;
CREATE EXTENSION pg_data_proxy;
CREATE SERVER prof_server FOREIGN DATA WRAPPER pg_data_proxy;
\o /dev/null
-- Write a Parquet file, because a DuckDB table belongs to the backend that made it and each scan runs in another backend.
SELECT duckdb.raw_query($duck$
  COPY (SELECT i::BIGINT AS id, 'name-' || i AS name,
    CAST(i % 100000 AS DECIMAL(10,2)) / 100 AS amount,
    TIMESTAMP '2026-01-01' + to_seconds(i) AS stamp, '{"k":' || i || '}' AS payload FROM range(1000000) t(i))
  TO '/tmp/mem_rows.parquet' (FORMAT PARQUET);
$duck$);
\o
CREATE FUNCTION data_proxy.mem_read(jsonb) RETURNS TABLE(id bigint, name text, amount numeric, stamp timestamp, payload text)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
BEGIN
  RETURN QUERY SELECT r['id']::bigint, r['name']::text, r['amount']::numeric, r['stamp']::timestamp, r['payload']::text
  FROM duckdb.query('SELECT id, name, amount, stamp, payload FROM read_parquet(''/tmp/mem_rows.parquet'')') r;
END $$;
CREATE FOREIGN TABLE public.mem_fdw(id bigint, name text, amount numeric, stamp timestamp, payload jsonb)
SERVER prof_server OPTIONS (read_function 'data_proxy.mem_read');
