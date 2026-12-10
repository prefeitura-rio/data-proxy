-- Fixture of `nu scripts/plugin.nu cancel`.
-- cancel_rows: a foreign table whose reader runs a DuckDB query that takes far longer than the deadline.
-- cancel_ok:   a foreign table that answers at once, so a new scan shows that the server still works.

CREATE EXTENSION pg_data_proxy;
CREATE SERVER proxy_cancel FOREIGN DATA WRAPPER pg_data_proxy;

CREATE FUNCTION data_proxy.cancel_read(request jsonb) RETURNS TABLE (id bigint)
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
BEGIN
  -- pg_duckdb needs a literal query during planning to resolve result types.
  RETURN QUERY EXECUTE format('SELECT r[''id'']::bigint FROM duckdb.query(%L) AS r',
    'SELECT sum(a.range * b.range) AS id FROM range(0, 3000000) a, range(0, 3000000) b');
END
$$;

CREATE FOREIGN TABLE public.cancel_rows (id bigint)
SERVER proxy_cancel OPTIONS (read_function 'data_proxy.cancel_read');

CREATE FUNCTION data_proxy.cancel_ok(request jsonb) RETURNS TABLE (id bigint)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog AS 'SELECT 1::bigint';

CREATE FOREIGN TABLE public.cancel_ok (id bigint)
SERVER proxy_cancel OPTIONS (read_function 'data_proxy.cancel_ok');
