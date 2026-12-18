setup
{
  CREATE EXTENSION pg_data_proxy;
  DO $$ BEGIN EXECUTE pg_read_file(current_setting('test.sdk_fixture')); END $$;
  CREATE SERVER cancel FOREIGN DATA WRAPPER pg_data_proxy;
  CREATE FUNCTION backends.cancel(jsonb) RETURNS SETOF record LANGUAGE plpgsql STABLE AS $$
  BEGIN
    IF current_setting('test.timeout_mode',true) = 'on' THEN
      PERFORM pg_sleep(60);
    ELSE
      PERFORM pg_advisory_xact_lock(92401);
    END IF;
    RETURN QUERY SELECT 42::bigint;
  END $$;
  CREATE FOREIGN TABLE cancel_rows(id bigint) SERVER cancel OPTIONS(backends 'cancel');
  SELECT data_proxy.sdk_bind('cancel_rows','backends.cancel(jsonb)');
  CREATE FUNCTION cancel_scan() RETURNS text LANGUAGE plpgsql AS $$
  BEGIN
    PERFORM * FROM cancel_rows;
    RAISE EXCEPTION 'scan ignored cancellation';
  EXCEPTION WHEN query_canceled THEN RETURN SQLSTATE;
  END $$;
}

teardown
{
  DROP FOREIGN TABLE cancel_rows;
  DROP FUNCTION backends.cancel(jsonb), cancel_scan();
  DROP SERVER cancel;
  DROP EXTENSION pg_data_proxy CASCADE;
}

session reader
setup { SET application_name = 'core-isolation-reader'; SELECT set_config('request.jwt.claims',jsonb_build_object('sub','all')::text,false); }
step scan { SELECT cancel_scan(); }
step timed_scan { SET test.timeout_mode = 'on'; SET statement_timeout = '100ms'; SELECT cancel_scan(); }
step usable { SELECT * FROM cancel_rows; }

teardown { RESET statement_timeout; RESET test.timeout_mode; SELECT * FROM cancel_rows; }

session controller
step hold { SELECT pg_advisory_lock(92401); }
step cancel { SELECT pg_cancel_backend(pid) AS cancelled FROM pg_stat_activity WHERE application_name = 'core-isolation-reader'; }
step release { SELECT pg_advisory_unlock(92401); }

permutation hold scan cancel release usable

permutation timed_scan(*)
