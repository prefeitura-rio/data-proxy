SELECT 'CREATE ROLE http_authenticated NOLOGIN' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname='http_authenticated') \gexec
SELECT format('GRANT %I TO http_authenticated',:'http_role') \gexec
-- Shared HTTP contracts use each component's real foreign and native relations.
CREATE SCHEMA http_alternate;
COMMENT ON SCHEMA http_alternate IS 'Alternate schema for HTTP profile tests';
CREATE FUNCTION http_alternate.fixture_marker() RETURNS integer LANGUAGE sql AS 'SELECT 2';
COMMENT ON FUNCTION http_alternate.fixture_marker() IS 'Alternate HTTP profile marker';
SELECT format('GRANT USAGE ON SCHEMA http_alternate TO %I',:'http_role') \gexec
SELECT format('GRANT EXECUTE ON FUNCTION http_alternate.fixture_marker() TO %I',:'http_role') \gexec

SELECT format('CREATE FUNCTION %1$I.fixture_marker() RETURNS integer LANGUAGE sql AS ''SELECT 1''',:'http_schema') \gexec
SELECT format('COMMENT ON FUNCTION %I.fixture_marker() IS %L',:'http_schema','Default HTTP profile marker') \gexec
SELECT format('CREATE FUNCTION %I.fixture_role() RETURNS text LANGUAGE sql STABLE AS ''SELECT current_user::text''',:'http_schema') \gexec
SELECT format('COMMENT ON FUNCTION %I.fixture_role() IS %L',:'http_schema','Current HTTP database role') \gexec
SELECT format($ddl$
  CREATE FUNCTION %I.fixture_error(state text) RETURNS void LANGUAGE plpgsql AS $body$
  BEGIN RAISE EXCEPTION 'fixture error' USING ERRCODE = state; END $body$
$ddl$,:'http_schema') \gexec
SELECT format('COMMENT ON FUNCTION %I.fixture_error(text) IS %L',:'http_schema','Error for HTTP status translation tests') \gexec
SELECT format('CREATE TABLE %I.fixture_parents(id bigint PRIMARY KEY,label text)',:'http_schema') \gexec
SELECT format('COMMENT ON TABLE %I.fixture_parents IS %L',:'http_schema','Parents for shared HTTP computed relationships') \gexec
SELECT format('INSERT INTO %I.fixture_parents VALUES (1,''one''),(2,''two'')',:'http_schema') \gexec
SELECT format($ddl$
  CREATE FUNCTION %1$I.fixture_parent(%1$I.%2$I) RETURNS SETOF %1$I.fixture_parents
  LANGUAGE sql STABLE ROWS 1 AS $body$ SELECT * FROM %1$I.fixture_parents WHERE id = $1.id $body$
$ddl$,:'http_schema',:'http_foreign') \gexec
SELECT format($ddl$
  CREATE FUNCTION %1$I.fixture_parent(%1$I.%2$I) RETURNS SETOF %1$I.fixture_parents
  LANGUAGE sql STABLE ROWS 1 AS $body$ SELECT * FROM %1$I.fixture_parents WHERE id = $1.id $body$
$ddl$,:'http_schema',:'http_native') \gexec
SELECT format('COMMENT ON FUNCTION %1$I.fixture_parent(%1$I.%2$I) IS %3$L',:'http_schema',:'http_foreign','Parent of a foreign HTTP row') \gexec
SELECT format('COMMENT ON FUNCTION %1$I.fixture_parent(%1$I.%2$I) IS %3$L',:'http_schema',:'http_native','Parent of a native HTTP row') \gexec
SELECT format('GRANT SELECT ON %I.fixture_parents TO %I',:'http_schema',:'http_role') \gexec
SELECT format('GRANT EXECUTE ON FUNCTION %1$I.fixture_marker(), %1$I.fixture_role(), %1$I.fixture_error(text), %1$I.fixture_parent(%1$I.%3$I), %1$I.fixture_parent(%1$I.%4$I) TO %2$I',:'http_schema',:'http_role',:'http_foreign',:'http_native') \gexec
