{% from "postgres/macros.sql" import sql_literal %}
-- =============================================================================
-- context: test helpers that need values of the running fixture.
--
-- `scripts/plugin.nu prepare duckdb` renders this file with minijinja after setup.sql.
-- The application tests load it with `\ir :fixtures/context.sql`.
--
-- Input variables: literal_probe, schema, data_path.
--
-- Functions:
--   literal_probe()             a rendered string literal, to test quoting
--   publish(table, backends)    owner-only publication for the fixture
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


-- Publish the fixture's canonical foreign tables without per-table readers.
CREATE FUNCTION plugin_test.publish(p_table text, p_backends jsonb DEFAULT '[{"backend":"duckdb","source":"ducklake","coverage":"synced"}]') RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM data_proxy.publish('default__plugin', p_table, jsonb_build_object(
    'source','p.default__plugin.rows', 'scope','default.plugin.rows', 'claim','app.claim_sub',
    'settings', jsonb_build_object('data_path', {{ sql_literal(data_path) }}),
    'rls','[{"col":"id","ut":"id","ty":"BIGINT","grp":null}]'::jsonb,
    'columns','[{"name":"id","type":"bigint","source_type":"BIGINT"},{"name":"flag","type":"boolean","source_type":"BOOLEAN"},{"name":"name","type":"text","source_type":"VARCHAR"},{"name":"amount","type":"numeric","source_type":"DECIMAL(18,2)"},{"name":"payload","type":"jsonb","source_type":"VARIANT"},{"name":"stamp","type":"timestamp","source_type":"TIMESTAMP"}]'::jsonb,
    'backends',p_backends));
END $$;
REVOKE ALL ON FUNCTION plugin_test.publish(text,jsonb) FROM PUBLIC;

CREATE FUNCTION plugin_test.selected(selection jsonb, id bigint) RETURNS boolean LANGUAGE plpgsql IMMUTABLE AS $$
BEGIN
  CASE selection ->> 'type'
    WHEN 'all' THEN RETURN true;
    WHEN 'range' THEN RETURN id >= (selection ->> 'lower')::bigint AND id < (selection ->> 'upper')::bigint;
    WHEN 'remainder' THEN RETURN id IS NULL OR id < (selection ->> 'start')::bigint OR id >= (selection ->> 'end')::bigint;
    ELSE RAISE EXCEPTION 'unsupported fixture selection: %', selection;
  END CASE;
END $$;
REVOKE ALL ON FUNCTION plugin_test.selected(jsonb,bigint) FROM PUBLIC;
CREATE FUNCTION backends.reference(request jsonb) RETURNS SETOF record LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, pg_temp AS $$
DECLARE restricted boolean;
BEGIN
  IF request -> 'policy' = '{"all":true}'::jsonb THEN restricted := false;
  ELSIF request -> 'policy' = '{"any_of":[{"all_of":[{"column":"id","type":"BIGINT","values":["1"]}]}]}'::jsonb THEN restricted := true;
  ELSE RAISE EXCEPTION 'unexpected fixture policy: %', request -> 'policy'; END IF;
  RETURN QUERY SELECT r.* FROM plugin_test.reference r WHERE (NOT restricted OR r.id = 1) AND EXISTS (
    SELECT FROM jsonb_array_elements(request -> 'sources') s
    WHERE EXISTS (SELECT FROM jsonb_array_elements(s -> 'include') i WHERE plugin_test.selected(i,r.id))
    AND NOT EXISTS (SELECT FROM jsonb_array_elements(s -> 'exclude') e WHERE plugin_test.selected(e,r.id))
  );
END $$;
REVOKE ALL ON FUNCTION backends.reference(jsonb) FROM PUBLIC;
SELECT backends.register('reference', 'backends.reference(jsonb)', 1, '{}', '{}');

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
  INSERT INTO plugin_test.reference VALUES (5,true,'published',5.0,NULL,NULL);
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
