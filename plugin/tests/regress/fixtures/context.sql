{% from "postgres/macros.sql" import sql_literal %}
-- Preserve generated query literals under either PostgreSQL string setting.
CREATE FUNCTION plugin_test.literal_probe() RETURNS text LANGUAGE sql AS $$
  SELECT {{ sql_literal(literal_probe) }}
$$;

-- Model a second source with disjoint coverage through the actual routing plan.
CREATE FUNCTION {{ schema }}.rows_fallback(p_where text,p_remaining text) RETURNS void
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
BEGIN
  PERFORM duckdb.raw_query('CREATE OR REPLACE VIEW fallback_default__plugin_rows AS SELECT * FROM "dl_default__plugin".rows ' ||
    data_proxy.and_where(p_where,p_remaining));
END
$$;
REVOKE ALL ON FUNCTION {{ schema }}.rows_fallback(text,text) FROM public;

-- Publish through a second backend to test the reader's transaction snapshot.
CREATE FUNCTION plugin_test.publish_next() RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
BEGIN
  PERFORM duckdb.raw_query('LOAD httpfs; LOAD postgres_scanner; LOAD ducklake');
  PERFORM duckdb.raw_query('ATTACH IF NOT EXISTS ''ducklake:ducklake_catalog'' AS publisher (DATA_PATH ''{{ data_path }}'', METADATA_SCHEMA ''{{ schema }}'', DATA_INLINING_ROW_LIMIT 0)');
  PERFORM duckdb.raw_query('INSERT INTO publisher.rows VALUES (5,true,''published'',5.0,NULL,NULL)');
END
$$;
REVOKE ALL ON FUNCTION plugin_test.publish_next() FROM public;

-- Publish one distinct row through a second backend and return nothing.
CREATE FUNCTION plugin_test.publish_row(p_id bigint) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
BEGIN
  PERFORM duckdb.raw_query('LOAD httpfs; LOAD postgres_scanner; LOAD ducklake');
  PERFORM duckdb.raw_query('ATTACH IF NOT EXISTS ''ducklake:ducklake_catalog'' AS publisher (DATA_PATH ''{{ data_path }}'', METADATA_SCHEMA ''{{ schema }}'', DATA_INLINING_ROW_LIMIT 0)');
  PERFORM duckdb.raw_query(format('INSERT INTO publisher.rows VALUES (%s,true,''boundary'',9.0,NULL,NULL)', p_id));
END
$$;
REVOKE ALL ON FUNCTION plugin_test.publish_row(bigint) FROM public;

-- Publish more groups than the HTTP cap without changing the plugin row boundary.
CREATE FUNCTION plugin_test.publish_groups() RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path=pg_catalog AS $$
BEGIN
  PERFORM duckdb.raw_query('LOAD httpfs; LOAD postgres_scanner; LOAD ducklake');
  PERFORM duckdb.raw_query('ATTACH IF NOT EXISTS ''ducklake:ducklake_catalog'' AS publisher (DATA_PATH ''{{ data_path }}'', METADATA_SCHEMA ''{{ schema }}'', DATA_INLINING_ROW_LIMIT 0)');
  PERFORM duckdb.raw_query('INSERT INTO publisher.rows SELECT 10000+n,n%2=0,''group-''||n::VARCHAR,0,NULL,NULL FROM range(1,2101) t(n)');
END
$$;
REVOKE ALL ON FUNCTION plugin_test.publish_groups() FROM public;
