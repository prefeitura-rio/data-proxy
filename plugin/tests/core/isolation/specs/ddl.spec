setup
{
  CREATE EXTENSION pg_data_proxy;
  DO $$ BEGIN EXECUTE pg_read_file(current_setting('test.sdk_fixture')); END $$;
  CREATE FUNCTION backends.ddl(jsonb) RETURNS SETOF record LANGUAGE sql STABLE AS 'SELECT 1::bigint';
  CREATE SERVER ddl FOREIGN DATA WRAPPER pg_data_proxy;
  CREATE FOREIGN TABLE ddl_rows(id bigint) SERVER ddl OPTIONS(backends 'ddl');
  SELECT data_proxy.sdk_bind('ddl_rows','backends.ddl(jsonb)');
}

teardown
{
  DROP FUNCTION backends.ddl(jsonb);
  DROP SERVER ddl;
  DROP EXTENSION pg_data_proxy CASCADE;
}

session reader
setup { SELECT set_config('request.jwt.claims',jsonb_build_object('sub','all')::text,false); }
step open_cursor { BEGIN; DECLARE r CURSOR FOR SELECT * FROM ddl_rows; FETCH 1 FROM r; }
step commit_reader { COMMIT; }
step absent { SELECT to_regclass('ddl_rows') IS NULL AS dropped; }

session writer
step rename { ALTER FOREIGN TABLE ddl_rows RENAME COLUMN id TO identifier; }
step restore { ALTER FOREIGN TABLE ddl_rows RENAME COLUMN identifier TO id; }
step drop_table { DROP FOREIGN TABLE ddl_rows; }

permutation open_cursor rename commit_reader restore open_cursor drop_table commit_reader absent
