{% from "postgres/macros.sql" import sql_literal %}
-- =============================================================================
-- context: test helpers that need values of the running fixture.
--
-- `scripts/plugin.nu prepare` renders this file with minijinja after setup.sql.
-- The application tests load it with `\ir :fixtures/context.sql`.
--
-- Input variables: literal_probe, schema, data_path.
--
-- Functions:
--   literal_probe()             a rendered string literal, to test quoting
--   <schema>.rows_fallback()    a second source with disjoint coverage
--   publish_row_5()             publish row id 5 from a second connection
--   publish_boundary_row(id)    publish one boundary row from a second connection
--   publish_many_groups()       publish 2100 rows with distinct ids
--
-- The three publish functions run in a second backend (through dblink). They test
-- that a reader keeps the snapshot of its own transaction.
-- =============================================================================


-- ==== Quoting ================================================================

-- Return the literal that sql_literal renders. The test compares it with the expected
-- text under both values of standard_conforming_strings.
CREATE FUNCTION plugin_test.literal_probe() RETURNS text LANGUAGE sql AS $$
  SELECT {{ sql_literal(literal_probe) }}
$$;


-- ==== A second source with disjoint coverage =================================

-- Model a fallback source through the actual routing plan: it creates the DuckDB view
-- that reads the rows which the main source does not cover.
CREATE FUNCTION {{ schema }}.rows_fallback(p_where text, p_remaining text) RETURNS void
LANGUAGE plpgsql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
BEGIN
  PERFORM duckdb.raw_query('CREATE OR REPLACE VIEW fallback_default__plugin_rows AS '
    || 'SELECT * FROM "dl_default__plugin".rows '
    || data_proxy.and_where(p_where, p_remaining));
END
$$;
REVOKE ALL ON FUNCTION {{ schema }}.rows_fallback(text, text) FROM public;


-- ==== Publication from a second backend ======================================

-- Publish row id 5 ('published'). Tests use it to move the DuckLake snapshot while
-- another transaction is open.
CREATE FUNCTION plugin_test.publish_row_5() RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
BEGIN
  PERFORM duckdb.raw_query('LOAD httpfs; LOAD postgres_scanner; LOAD ducklake');
  PERFORM duckdb.raw_query('ATTACH IF NOT EXISTS ''ducklake:ducklake_catalog'' AS publisher ('
    || 'DATA_PATH ''{{ data_path }}'', METADATA_SCHEMA ''{{ schema }}'', DATA_INLINING_ROW_LIMIT 0)');
  PERFORM duckdb.raw_query('INSERT INTO publisher.rows VALUES (5,true,''published'',5.0,NULL,NULL)');
END
$$;
REVOKE ALL ON FUNCTION plugin_test.publish_row_5() FROM public;

-- Publish one row with the given id ('boundary'). Tests use it to check the boundary
-- between two snapshots.
CREATE FUNCTION plugin_test.publish_boundary_row(p_id bigint) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
BEGIN
  PERFORM duckdb.raw_query('LOAD httpfs; LOAD postgres_scanner; LOAD ducklake');
  PERFORM duckdb.raw_query('ATTACH IF NOT EXISTS ''ducklake:ducklake_catalog'' AS publisher ('
    || 'DATA_PATH ''{{ data_path }}'', METADATA_SCHEMA ''{{ schema }}'', DATA_INLINING_ROW_LIMIT 0)');
  PERFORM duckdb.raw_query(format('INSERT INTO publisher.rows VALUES (%s,true,''boundary'',9.0,NULL,NULL)', p_id));
END
$$;
REVOKE ALL ON FUNCTION plugin_test.publish_boundary_row(bigint) FROM public;

-- Publish 2100 rows with ids 10001 to 12100. That is more groups than the HTTP cap of 1000,
-- and the plugin row boundary does not change.
CREATE FUNCTION plugin_test.publish_many_groups() RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog AS $$
BEGIN
  PERFORM duckdb.raw_query('LOAD httpfs; LOAD postgres_scanner; LOAD ducklake');
  PERFORM duckdb.raw_query('ATTACH IF NOT EXISTS ''ducklake:ducklake_catalog'' AS publisher ('
    || 'DATA_PATH ''{{ data_path }}'', METADATA_SCHEMA ''{{ schema }}'', DATA_INLINING_ROW_LIMIT 0)');
  PERFORM duckdb.raw_query('INSERT INTO publisher.rows '
    || 'SELECT 10000+n, n%2=0, ''group-''||n::VARCHAR, 0, NULL, NULL FROM range(1,2101) t(n)');
END
$$;
REVOKE ALL ON FUNCTION plugin_test.publish_many_groups() FROM public;
