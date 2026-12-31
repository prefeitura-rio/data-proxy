setup
{
  CREATE EXTENSION pg_duckdb;
  CREATE EXTENSION pg_data_proxy;
  CREATE EXTENSION postgres_fdw;
  DO $$ BEGIN
    EXECUTE pg_read_file(current_setting('test.sdk_fixture'));
    EXECUTE pg_read_file(current_setting('test.engine_fixture'));
  END $$;
  CREATE ROLE engine_remote LOGIN SUPERUSER;
  DO $$ BEGIN
    EXECUTE format('ALTER ROLE engine_remote SET request.jwt.claims = %L',jsonb_build_object('sub','all')::text);
    EXECUTE format('CREATE SERVER engine FOREIGN DATA WRAPPER postgres_fdw OPTIONS(host %L,port %L,dbname %L)',
      split_part(current_setting('unix_socket_directories'),',',1),current_setting('port'),current_database());
  END $$;
  CREATE USER MAPPING FOR CURRENT_USER SERVER engine OPTIONS(user 'engine_remote',password_required 'false');
  CREATE FOREIGN TABLE public.engine_rows(id bigint) SERVER engine OPTIONS(schema_name 'public',table_name 'cancel_rows');
  CREATE FOREIGN TABLE public.engine_ok(id bigint) SERVER engine OPTIONS(schema_name 'public',table_name 'cancel_ok');
}

teardown
{
  DROP FOREIGN TABLE engine_rows, engine_ok, cancel_rows, cancel_ok;
  DROP SERVER engine CASCADE;
  DROP ROLE engine_remote;
  DROP FUNCTION backends.cancel_read(jsonb), backends.cancel_ok(jsonb);
  DROP SERVER proxy_cancel;
  DROP EXTENSION postgres_fdw;
  DROP EXTENSION pg_data_proxy CASCADE;
  DROP EXTENSION pg_duckdb;
}

session scan_session
setup { SET application_name = 'duckdb-isolation-scan'; }
step scan { SELECT * FROM engine_rows; }
step timed_scan { SET statement_timeout = '250ms'; SELECT * FROM engine_rows; }
teardown
{
  RESET statement_timeout;
  DO $$ BEGIN
    IF (SELECT id FROM public.engine_ok) IS DISTINCT FROM 1 THEN RAISE EXCEPTION 'engine unusable after cancellation'; END IF;
  END $$;
}

session controller
step cancel
{
  DO $$ DECLARE deadline timestamptz := clock_timestamp() + interval '5 seconds'; BEGIN
    LOOP
      PERFORM pg_stat_clear_snapshot();
      EXIT WHEN EXISTS (SELECT FROM pg_stat_activity WHERE usename = 'engine_remote' AND state = 'active' AND query LIKE 'FETCH %');
      IF clock_timestamp() > deadline THEN RAISE EXCEPTION 'remote engine scan did not start'; END IF;
      PERFORM pg_sleep(0.005);
    END LOOP;
    IF NOT (SELECT pg_cancel_backend(pid) FROM pg_stat_activity WHERE application_name = 'duckdb-isolation-scan') THEN
      RAISE EXCEPTION 'could not cancel outer foreign scan';
    END IF;
  END $$;
}
step delivered { }

permutation scan(*) cancel delivered
permutation timed_scan(*)
