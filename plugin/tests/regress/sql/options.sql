\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
CREATE SERVER startup_options FOREIGN DATA WRAPPER pg_data_proxy OPTIONS (startup_cost '500');
CREATE FOREIGN TABLE default__plugin.startup_options(id bigint)
SERVER startup_options OPTIONS (backends 'duckdb');
CREATE FUNCTION pg_temp.startup(query text) RETURNS numeric LANGUAGE plpgsql AS $$
DECLARE plan jsonb; BEGIN
 EXECUTE 'EXPLAIN (FORMAT JSON) '||query INTO plan;
 RETURN (jsonb_path_query_first(plan,'$.** ? (@."Node Type" == "Foreign Scan")')->>'Startup Cost')::numeric;
END $$;
DO $$ DECLARE value text; BEGIN
 IF pg_temp.startup('SELECT * FROM default__plugin.startup_options')<>500 THEN RAISE EXCEPTION 'server cost ignored'; END IF;
 ALTER FOREIGN TABLE default__plugin.startup_options OPTIONS (ADD startup_cost '7.5');
 IF pg_temp.startup('SELECT * FROM default__plugin.startup_options')<>7.5 THEN RAISE EXCEPTION 'table cost ignored'; END IF;
 IF pg_temp.startup('SELECT count(*) FROM default__plugin.startup_options')<>7.5 THEN RAISE EXCEPTION 'upper cost ignored'; END IF;
 ALTER FOREIGN TABLE default__plugin.startup_options OPTIONS (DROP startup_cost);
 IF pg_temp.startup('SELECT * FROM default__plugin.startup_options')<>500 THEN RAISE EXCEPTION 'server fallback ignored'; END IF;
 FOREACH value IN ARRAY ARRAY['-1','NaN','Infinity',' 1','1 ','','invalid'] LOOP
  BEGIN
   EXECUTE format('ALTER SERVER startup_options OPTIONS (SET startup_cost %L)',value);
   RAISE EXCEPTION 'invalid server cost succeeded: %',value;
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;
  BEGIN
   EXECUTE format('ALTER FOREIGN TABLE default__plugin.startup_options OPTIONS (ADD startup_cost %L)',value);
   RAISE EXCEPTION 'invalid table cost succeeded: %',value;
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;
 END LOOP;
 ALTER SERVER startup_options OPTIONS (SET startup_cost '0');
 IF pg_temp.startup('SELECT * FROM default__plugin.startup_options')<>0 THEN RAISE EXCEPTION 'zero cost ignored'; END IF;
END $$;
DO $$ DECLARE value text; BEGIN
 FOREACH value IN ARRAY ARRAY['',',duckdb','duckdb,','duckdb,,duckdb',':ducklake','duckdb:',
  'duckdb:a:b','DuckDB','Duck:x','duckdb:two words','duckdb:a"b',E'duckdb:a\tb',E'duckdb:a\nb',
  '"duckdb"','duckdb;select','duckdb/other'] LOOP
  BEGIN
   EXECUTE format('CREATE FOREIGN TABLE default__plugin.invalid_backend(id bigint) SERVER startup_options OPTIONS (backends %L)',value);
   RAISE EXCEPTION 'invalid backend list succeeded: %',value;
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;
 END LOOP;
 FOREACH value IN ARRAY ARRAY['duckdb:bq-prod','duckdb:My-BQ.Connection','duckdb:a.b',
  'duckdb','duckdb:ducklake','duckdb:a,duckdb:b',repeat('a',80)] LOOP
  EXECUTE format('CREATE FOREIGN TABLE default__plugin.valid_backend(id bigint) SERVER startup_options OPTIONS (backends %L)',value);
  DROP FOREIGN TABLE default__plugin.valid_backend;
 END LOOP;
END $$;
DROP FOREIGN TABLE default__plugin.startup_options;
DROP SERVER startup_options;
\o
SELECT 'pg_data_proxy startup options passed';
