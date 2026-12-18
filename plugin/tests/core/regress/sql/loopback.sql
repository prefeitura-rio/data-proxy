\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages = warning;
CREATE EXTENSION pg_data_proxy;
CREATE EXTENSION postgres_fdw;
\getenv shared_fixtures PLUGIN_SHARED_FIXTURES
\ir :shared_fixtures/sdk.sql
CREATE SCHEMA loopback;
CREATE TABLE loopback.source(id bigint, owner text);
INSERT INTO loopback.source VALUES (1,'a'),(2,'b'),(3,'a'),(4,'b');
CREATE FUNCTION backends.loopback(jsonb) RETURNS SETOF record LANGUAGE sql STABLE AS $$
  SELECT id FROM loopback.source
  WHERE owner = nullif(current_setting('request.jwt.claims',true),'')::jsonb ->> 'sub'
$$;
CREATE SERVER loopback_core FOREIGN DATA WRAPPER pg_data_proxy;
CREATE FOREIGN TABLE loopback.rows(id bigint) SERVER loopback_core OPTIONS(backends 'loopback');
SELECT data_proxy.sdk_bind('loopback.rows','backends.loopback(jsonb)');
CREATE ROLE loopback_a LOGIN;
CREATE ROLE loopback_b LOGIN;
ALTER ROLE loopback_a SET request.jwt.claims = '{"sub":"a"}';
ALTER ROLE loopback_b SET request.jwt.claims = '{"sub":"b"}';
GRANT USAGE ON SCHEMA loopback, data_proxy TO loopback_a, loopback_b;
GRANT SELECT ON loopback.rows TO loopback_a, loopback_b;
DO $$ BEGIN
  EXECUTE format('CREATE SERVER loopback_a FOREIGN DATA WRAPPER postgres_fdw OPTIONS(host %L, port %L, dbname %L, fetch_size %L)',
    coalesce(nullif(split_part(current_setting('unix_socket_directories'),',',1),''),'127.0.0.1'),current_setting('port'),current_database(),'1');
  EXECUTE format('CREATE SERVER loopback_b FOREIGN DATA WRAPPER postgres_fdw OPTIONS(host %L, port %L, dbname %L, fetch_size %L)',
    coalesce(nullif(split_part(current_setting('unix_socket_directories'),',',1),''),'127.0.0.1'),current_setting('port'),current_database(),'1');
END $$;
CREATE USER MAPPING FOR CURRENT_USER SERVER loopback_a OPTIONS(user 'loopback_a',password_required 'false');
CREATE USER MAPPING FOR CURRENT_USER SERVER loopback_b OPTIONS(user 'loopback_b',password_required 'false');
CREATE FOREIGN TABLE loopback.a(id bigint) SERVER loopback_a OPTIONS(schema_name 'loopback',table_name 'rows');
CREATE FOREIGN TABLE loopback.b(id bigint) SERVER loopback_b OPTIONS(schema_name 'loopback',table_name 'rows');
DO $$ BEGIN
  IF (SELECT array_agg(id ORDER BY id) FROM loopback.a) IS DISTINCT FROM ARRAY[1,3]::bigint[]
    OR (SELECT array_agg(id ORDER BY id) FROM loopback.b) IS DISTINCT FROM ARRAY[2,4]::bigint[]
    OR EXISTS (SELECT FROM loopback.a JOIN loopback.b USING(id)) THEN
    RAISE EXCEPTION 'loopback sessions leaked identities or lost cursor batches';
  END IF;
END $$;
DO $$ DECLARE plan jsonb; BEGIN
  EXECUTE 'EXPLAIN (VERBOSE, FORMAT JSON) SELECT a.id, b.id FROM loopback.a a JOIN loopback.a b USING(id)' INTO plan;
  IF NOT EXISTS (SELECT FROM jsonb_path_query(plan,'$.**."Remote SQL"') q WHERE q::text LIKE '%loopback%') THEN
    RAISE EXCEPTION 'postgres_fdw did not explain the nested foreign scan';
  END IF;
END $$;
\o
BEGIN;
DECLARE remote_rows SCROLL CURSOR FOR SELECT id FROM loopback.a ORDER BY id;
FETCH 1 FROM remote_rows;
FETCH ALL FROM remote_rows;
MOVE BACKWARD ALL FROM remote_rows;
FETCH ALL FROM remote_rows;
CLOSE remote_rows;
COMMIT;
\o /dev/null
SELECT postgres_fdw_disconnect_all();
ALTER ROLE loopback_a SET request.jwt.claims = '{"sub":"b"}';
DO $$ BEGIN
  IF (SELECT array_agg(id ORDER BY id) FROM loopback.a) IS DISTINCT FROM ARRAY[2,4]::bigint[] THEN
    RAISE EXCEPTION 'reconnected loopback session reused old claims';
  END IF;
END $$;
SELECT postgres_fdw_disconnect_all();
DROP SCHEMA loopback CASCADE;
DROP SERVER loopback_a CASCADE;
DROP SERVER loopback_b CASCADE;
DROP SERVER loopback_core;
DROP FUNCTION backends.loopback(jsonb);
DROP OWNED BY loopback_a, loopback_b;
DROP ROLE loopback_a, loopback_b;
DROP EXTENSION postgres_fdw;
DROP EXTENSION pg_data_proxy CASCADE;
\o
\echo ok - postgres_fdw loopback isolates identities, batches, cursors and reconnects
