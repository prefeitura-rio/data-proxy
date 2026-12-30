\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages=warning;
SELECT duckdb.raw_query('LOAD httpfs; LOAD postgres_scanner; LOAD ducklake');
SELECT duckdb.raw_query($q$ATTACH 'ducklake:ducklake_catalog' AS approx_writer
(DATA_PATH 's3://test-bucket/plugin/', METADATA_SCHEMA 'default__plugin')$q$);
SELECT duckdb.raw_query('CREATE TABLE approx_writer.approx_rows AS SELECT * FROM approx_writer.rows WHERE id IN (1,2,3)');
SELECT plugin_test.publish('approx_input','[{"backend":"duckdb","source":"ducklake","coverage":"synced","reference":"approx_rows"}]');
SELECT plugin_test.authenticate('all');
SET request.headers='{}';
DO $$ DECLARE actual bigint; BEGIN
  SELECT api.approx_count_distinct(id, 14) INTO actual FROM default__plugin.approx_input;
  IF abs(actual - 3) > 1 THEN RAISE EXCEPTION 'SQL aggregate differs: %', actual; END IF;
END $$;
CREATE AGGREGATE plugin_test.approx_count_distinct(anyelement,integer) (
 SFUNC=backends.duckdb__approximate_state, STYPE=bigint, INITCOND='0');
GRANT EXECUTE ON FUNCTION backends.duckdb__approximate_state(bigint,anyelement,integer) TO "user";
ALTER AGGREGATE plugin_test.approx_count_distinct(anyelement,integer) OWNER TO "user";
DO $$ DECLARE plan jsonb; BEGIN
 EXECUTE 'EXPLAIN (FORMAT JSON) SELECT plugin_test.approx_count_distinct(id,14) FROM default__plugin.approx_input' INTO plan;
 IF plan::text LIKE '%backend exact%' THEN RAISE EXCEPTION 'an untrusted aggregate entered backend execution'; END IF;
 EXECUTE 'EXPLAIN (FORMAT JSON) SELECT api.approx_count_distinct(id,id::integer) FROM default__plugin.approx_input' INTO plan;
 IF plan::text LIKE '%backend exact%' THEN RAISE EXCEPTION 'a nonconstant argument entered backend execution'; END IF;
END $$;
DROP AGGREGATE plugin_test.approx_count_distinct(anyelement,integer);
REVOKE EXECUTE ON FUNCTION backends.duckdb__approximate_state(bigint,anyelement,integer) FROM "user";
DO $$ DECLARE result jsonb; expected bigint; BEGIN
  SELECT count(DISTINCT id) INTO expected FROM plugin_test.reference WHERE id IN (1,2,3);
  SELECT * INTO result FROM api.approx_count_distinct('default__plugin','approx_input','id'::text);
  IF abs((result ->> 'approx_count_distinct')::bigint - expected)>1 THEN
    RAISE EXCEPTION 'approximate count differs: % / %',result,expected;
  END IF;
  SELECT * INTO result FROM api.approx_count_distinct('default__plugin','approx_input','id',filter=>'[{"column":"id","op":"lt","value":"-9223372036854775808"}]');
  IF result ->> 'approx_count_distinct' IS DISTINCT FROM '0' THEN
    RAISE EXCEPTION 'an empty input did not return zero: %',result;
  END IF;
END $$;
\echo ok - approximate counts run through the DuckDB request and preserve empty input
DO $$ DECLARE result jsonb; expected bigint; grouped jsonb; BEGIN
  SELECT count(DISTINCT id) INTO expected FROM plugin_test.reference WHERE id IN (1,2,3) AND name LIKE '%';
  SELECT * INTO result FROM api.approx_count_distinct('default__plugin','approx_input','id',filter=>'[{"column":"name","op":"like","value":"%"}]');
  IF abs((result ->> 'approx_count_distinct')::bigint - expected)>1 THEN
    RAISE EXCEPTION 'SQL wildcard differs: % / %',result,expected;
  END IF;
  SELECT * INTO result FROM api.approx_count_distinct('default__plugin','approx_input','id',filter=>'[{"column":"id","op":"in","value":[1,2]},{"column":"id","op":"gt","value":1}]');
  IF result ->> 'approx_count_distinct' IS DISTINCT FROM '1' THEN RAISE EXCEPTION 'IN and conjunction differ: %',result; END IF;
  SELECT jsonb_agg(value) INTO grouped FROM api.approx_count_distinct('default__plugin','approx_input','id',ARRAY['flag']) value;
  IF grouped IS NULL OR EXISTS(SELECT FROM jsonb_array_elements(grouped) r WHERE NOT (r ? 'flag' AND r ? 'approx_count_distinct')) THEN
    RAISE EXCEPTION 'grouped approximate response lost its keys: %',grouped;
  END IF;
END $$;
\echo ok - structured filters handle SQL wildcards and IN and grouping retains native keys
SELECT plugin_test.authenticate('restricted');
DO $$ DECLARE result jsonb; BEGIN
  SELECT * INTO result FROM api.approx_count_distinct('default__plugin','approx_input','id');
  IF result ->> 'approx_count_distinct' IS DISTINCT FROM '1' THEN RAISE EXCEPTION 'approximate count escaped policy: %',result; END IF;
END $$;
DO $$ BEGIN
 BEGIN
  PERFORM * FROM api.approx_count_distinct('default__plugin','approx_input','id',
   filter=>'[{"column":"id","op":"eq","value":2,"policy":{"all":true}}]');
  RAISE EXCEPTION 'a filter replaced authorization';
 EXCEPTION WHEN invalid_parameter_value THEN NULL; END;
END $$;
SELECT plugin_test.authenticate('denied');
DO $$ DECLARE result jsonb; BEGIN
  SELECT * INTO result FROM api.approx_count_distinct('default__plugin','approx_input','id');
  IF result ->> 'approx_count_distinct' IS DISTINCT FROM '0' THEN RAISE EXCEPTION 'denied count is not zero'; END IF;
END $$;
\echo ok - approximate counts apply policy and do not invoke a backend for a denied policy
SELECT plugin_test.authenticate('all');
DO $$ BEGIN
  BEGIN PERFORM * FROM api.approx_count_distinct('default__plugin','approx_input','id',"precision"=>3);
    RAISE EXCEPTION 'invalid precision succeeded'; EXCEPTION WHEN invalid_parameter_value THEN NULL; END;
  BEGIN PERFORM * FROM api.approx_count_distinct('default__plugin','approx_input','id',filter=>'[{"column":"id","op":"unknown","value":1}]');
    RAISE EXCEPTION 'unknown filter operator succeeded'; EXCEPTION WHEN invalid_parameter_value THEN NULL; END;
  BEGIN PERFORM * FROM api.approx_count_distinct('default__plugin','approx_input','id',filter=>'[{"column":"id","op":"eq","value":"1;SELECT 1"}]');
    RAISE EXCEPTION 'filter injection succeeded'; EXCEPTION WHEN invalid_text_representation THEN NULL; END;
END $$;
DO $$ BEGIN
 BEGIN
  PERFORM * FROM api.approx_count_distinct('other__secret','approx_input','id');
  RAISE EXCEPTION 'explicit schema expanded token reach';
 EXCEPTION WHEN insufficient_privilege THEN NULL; END;
 BEGIN
  PERFORM * FROM api.approx_count_distinct('default__plugin','approx_input','id',ARRAY['flag','flag']);
  RAISE EXCEPTION 'duplicate group succeeded';
 EXCEPTION WHEN invalid_parameter_value THEN NULL; END;
 BEGIN
  PERFORM * FROM api.approx_count_distinct('default__plugin','approx_input','id',ARRAY[NULL]::text[]);
  RAISE EXCEPTION 'NULL group succeeded';
 EXCEPTION WHEN invalid_parameter_value THEN NULL; END;
END $$;
SELECT backends.register('approx_plain','backends.duckdb(internal)','{}');
SELECT plugin_test.publish('approx_other','[{"backend":"approx_plain","source":"ducklake","coverage":"synced","reference":"approx_rows"}]');
DO $$ BEGIN
  BEGIN PERFORM * FROM api.approx_count_distinct('default__plugin','approx_other','id');
    RAISE EXCEPTION 'non-DuckDB approximation succeeded'; EXCEPTION WHEN feature_not_supported THEN NULL; END;
END $$;
\echo ok - invalid precision, filter injection and unsupported backends fail closed
SELECT backends.register('approx_capable','backends.duckdb(internal)','{"aggregates":["approx_count_distinct"]}');
SELECT plugin_test.publish('approx_capable','[{"backend":"approx_capable","source":"ducklake","coverage":"synced","reference":"approx_rows"}]');
DO $$ DECLARE result jsonb; BEGIN
  SELECT * INTO result FROM api.approx_count_distinct('default__plugin','approx_capable','id');
  IF abs((result ->> 'approx_count_distinct')::bigint - 3) > 1 THEN
    RAISE EXCEPTION 'the core still requires the DuckDB name rather than the aggregate capability: %', result;
  END IF;
END $$;
DROP FOREIGN TABLE default__plugin.approx_capable;
DELETE FROM data_proxy.meta WHERE table_name='approx_capable';
SELECT backends.unregister('approx_capable');
\echo ok - approximate counts dispatch to any backend that declares the capability
DROP FOREIGN TABLE default__plugin.approx_input, default__plugin.approx_other;
SELECT backends.unregister('approx_plain');
DELETE FROM data_proxy.meta WHERE table_name IN ('approx_input','approx_other');
RESET request.headers;
SELECT duckdb.raw_query('DROP TABLE approx_writer.approx_rows');
SELECT duckdb.raw_query('DETACH approx_writer');
\o
SELECT 'pg_data_proxy approximate counts passed';
