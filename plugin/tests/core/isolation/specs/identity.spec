setup
{
  CREATE EXTENSION pg_data_proxy;
  DO $$ BEGIN EXECUTE pg_read_file(current_setting('test.sdk_fixture')); END $$;
  CREATE TABLE isolation_source(id bigint, owner text, value integer);
  INSERT INTO isolation_source VALUES (1,'a',10),(2,'b',20);
  CREATE FUNCTION backends.isolation(jsonb) RETURNS SETOF record LANGUAGE sql STABLE AS $$
    SELECT id, value FROM public.isolation_source
    WHERE owner = current_setting('request.jwt.claims')::jsonb ->> 'sub'
  $$;
  CREATE SERVER isolation FOREIGN DATA WRAPPER pg_data_proxy;
  CREATE FOREIGN TABLE isolation_rows(id bigint,value integer) SERVER isolation OPTIONS(backends 'isolation');
  SELECT data_proxy.sdk_bind('isolation_rows','backends.isolation(jsonb)');
}

teardown
{
  DROP FOREIGN TABLE isolation_rows;
  DROP TABLE isolation_source;
  DROP FUNCTION backends.isolation(jsonb);
  DROP SERVER isolation;
  DROP EXTENSION pg_data_proxy CASCADE;
}

session a
setup { SELECT set_config('request.jwt.claims',jsonb_build_object('sub','a')::text,false); }
step begin_a { BEGIN ISOLATION LEVEL REPEATABLE READ READ ONLY; }
step read_a { SELECT * FROM isolation_rows; }
step commit_a { COMMIT; }

session b
setup { SELECT set_config('request.jwt.claims',jsonb_build_object('sub','b')::text,false); }
step read_b { SELECT * FROM isolation_rows; }
step change { UPDATE isolation_source SET value = 11 WHERE id = 1; }

permutation begin_a read_a read_b change read_a read_b commit_a read_a
