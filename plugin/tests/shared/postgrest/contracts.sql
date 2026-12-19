-- Additional objects for shared black-box HTTP contracts.
CREATE TABLE http_control.settings AS
SELECT :'http_schema'::text AS schema_name, :'http_foreign'::text AS foreign_name,
  :'http_native'::text AS native_name, :'http_role'::text AS request_role,
  current_user::text AS loader;
REVOKE ALL ON http_control.settings FROM PUBLIC;
COMMENT ON TABLE http_control.settings IS 'Owner-only names for HTTP fixture control';

SELECT format($ddl$
  CREATE FUNCTION %1$I.fixture_runtime() RETURNS jsonb LANGUAGE sql STABLE AS $body$
    SELECT jsonb_build_object('session_user',session_user,'role',current_user,
      'superuser',(SELECT rolsuper FROM pg_roles WHERE rolname=session_user),
      'prepared',EXISTS(SELECT FROM pg_prepared_statements),
      'timeout',current_setting('statement_timeout'))
  $body$
$ddl$,:'http_schema') \gexec
SELECT format('COMMENT ON FUNCTION %I.fixture_runtime() IS %L',:'http_schema','Current HTTP connection privileges and settings') \gexec

SELECT format($ddl$
  CREATE FUNCTION %1$I.fixture_computed(%1$I.%2$I) RETURNS numeric LANGUAGE sql STABLE AS $body$
    SELECT $1.id::numeric * 2 + coalesce($1.amount,0)
  $body$
$ddl$,:'http_schema',:'http_foreign') \gexec
SELECT format($ddl$
  CREATE FUNCTION %1$I.fixture_computed(%1$I.%2$I) RETURNS numeric LANGUAGE sql STABLE AS $body$
    SELECT $1.id::numeric * 2 + coalesce($1.amount,0)
  $body$
$ddl$,:'http_schema',:'http_native') \gexec
SELECT format($ddl$
  CREATE FUNCTION %1$I.fixture_nullable(%1$I.%2$I) RETURNS text LANGUAGE sql STABLE AS $body$
    SELECT CASE WHEN $1.id = 2 THEN NULL ELSE $1.name END
  $body$
$ddl$,:'http_schema',:'http_foreign') \gexec
SELECT format($ddl$
  CREATE FUNCTION %1$I.fixture_nullable(%1$I.%2$I) RETURNS text LANGUAGE sql STABLE AS $body$
    SELECT CASE WHEN $1.id = 2 THEN NULL ELSE $1.name END
  $body$
$ddl$,:'http_schema',:'http_native') \gexec
SELECT format('COMMENT ON FUNCTION %1$I.fixture_computed(%1$I.%2$I) IS %3$L',:'http_schema',:'http_foreign','Computed score of a foreign row') \gexec
SELECT format('COMMENT ON FUNCTION %1$I.fixture_computed(%1$I.%2$I) IS %3$L',:'http_schema',:'http_native','Computed score of a native row') \gexec
SELECT format('COMMENT ON FUNCTION %1$I.fixture_nullable(%1$I.%2$I) IS %3$L',:'http_schema',:'http_foreign','Nullable computed value of a foreign row') \gexec
SELECT format('COMMENT ON FUNCTION %1$I.fixture_nullable(%1$I.%2$I) IS %3$L',:'http_schema',:'http_native','Nullable computed value of a native row') \gexec

SELECT format($ddl$
  CREATE FUNCTION %1$I.fixture_children(%1$I.fixture_parents) RETURNS SETOF %1$I.%2$I
  LANGUAGE sql STABLE AS $body$ SELECT * FROM %1$I.%2$I WHERE id = $1.id OR ($1.id = 1 AND id = 3) $body$
$ddl$,:'http_schema',:'http_foreign') \gexec
SELECT format($ddl$
  CREATE FUNCTION %1$I.fixture_children_native(%1$I.fixture_parents) RETURNS SETOF %1$I.%2$I
  LANGUAGE sql STABLE AS $body$ SELECT * FROM %1$I.%2$I WHERE id = $1.id OR ($1.id = 1 AND id = 3) $body$
$ddl$,:'http_schema',:'http_native') \gexec
SELECT format('COMMENT ON FUNCTION %1$I.fixture_children(%1$I.fixture_parents) IS %2$L',:'http_schema','Foreign children of a fixture parent') \gexec
SELECT format('COMMENT ON FUNCTION %1$I.fixture_children_native(%1$I.fixture_parents) IS %2$L',:'http_schema','Native children of a fixture parent') \gexec
SELECT format('INSERT INTO %I.fixture_parents VALUES (99,NULL),(100,''empty'')',:'http_schema') \gexec

SELECT format('CREATE VIEW %1$I.fixture_view AS SELECT id,flag,name,amount,payload,stamp FROM %1$I.%2$I',:'http_schema',:'http_foreign') \gexec
SELECT format('CREATE VIEW %1$I.fixture_native_view AS SELECT id,flag,name,amount,payload,stamp FROM %1$I.%2$I',:'http_schema',:'http_native') \gexec
SELECT format('CREATE VIEW %1$I.fixture_nested AS SELECT id AS row_id,name AS display_name,amount AS score FROM %1$I.fixture_view',:'http_schema') \gexec
SELECT format('CREATE VIEW %1$I.fixture_native_nested AS SELECT id AS row_id,name AS display_name,amount AS score FROM %1$I.fixture_native_view',:'http_schema') \gexec
SELECT format('CREATE VIEW %1$I."fixture_ação" AS SELECT id AS "Identificador",name AS "nome é",amount AS "Preço.R$" FROM %1$I.fixture_view',:'http_schema') \gexec
SELECT format('CREATE VIEW %1$I."native_ação" AS SELECT id AS "Identificador",name AS "nome é",amount AS "Preço.R$" FROM %1$I.fixture_native_view',:'http_schema') \gexec
SELECT format('CREATE TABLE %I.fixture_private(id integer)',:'http_schema') \gexec
SELECT format('COMMENT ON TABLE %I.fixture_private IS %L',:'http_schema','Private OpenAPI privilege sentinel') \gexec

SELECT format('COMMENT ON VIEW %I.fixture_view IS %L',:'http_schema','Foreign row projection for HTTP tests') \gexec
SELECT format('COMMENT ON VIEW %I.fixture_native_view IS %L',:'http_schema','Native row projection for HTTP tests') \gexec
SELECT format('COMMENT ON VIEW %I.fixture_nested IS %L',:'http_schema','Nested foreign projection for HTTP tests') \gexec
SELECT format('COMMENT ON VIEW %I.fixture_native_nested IS %L',:'http_schema','Nested native projection for HTTP tests') \gexec
SELECT format('COMMENT ON VIEW %I."fixture_ação" IS %L',:'http_schema','Quoted foreign projection for HTTP tests') \gexec
SELECT format('COMMENT ON VIEW %I."native_ação" IS %L',:'http_schema','Quoted native projection for HTTP tests') \gexec

SELECT format('GRANT SELECT ON %1$I.fixture_view,%1$I.fixture_native_view,%1$I.fixture_nested,%1$I.fixture_native_nested,%1$I."fixture_ação",%1$I."native_ação" TO %2$I',:'http_schema',:'http_role') \gexec
SELECT format('GRANT EXECUTE ON FUNCTION %1$I.fixture_runtime(),%1$I.fixture_computed(%1$I.%3$I),%1$I.fixture_computed(%1$I.%4$I),%1$I.fixture_nullable(%1$I.%3$I),%1$I.fixture_nullable(%1$I.%4$I),%1$I.fixture_children(%1$I.fixture_parents),%1$I.fixture_children_native(%1$I.fixture_parents) TO %2$I',:'http_schema',:'http_role',:'http_foreign',:'http_native') \gexec

SELECT format('COMMENT ON FOREIGN TABLE %I.%I IS %L',:'http_schema',:'http_foreign',E'HTTP foreign rows

Shared read-only foreign-table contract') \gexec
SELECT format($ddl$
  CREATE FUNCTION %1$I.fixture_records() RETURNS SETOF %1$I.%2$I LANGUAGE sql STABLE AS $body$
    SELECT * FROM %1$I.%2$I
  $body$
$ddl$,:'http_schema',:'http_foreign') \gexec
SELECT format($ddl$
  CREATE FUNCTION %1$I.fixture_records_native() RETURNS SETOF %1$I.%2$I LANGUAGE sql STABLE AS $body$
    SELECT * FROM %1$I.%2$I
  $body$
$ddl$,:'http_schema',:'http_native') \gexec
SELECT format('COMMENT ON FUNCTION %I.fixture_records() IS %L',:'http_schema','Table-valued foreign HTTP read') \gexec
SELECT format('COMMENT ON FUNCTION %I.fixture_records_native() IS %L',:'http_schema','Table-valued native HTTP read') \gexec
SELECT format('GRANT EXECUTE ON FUNCTION %1$I.fixture_records(),%1$I.fixture_records_native() TO %2$I',:'http_schema',:'http_role') \gexec

SELECT format('CREATE VIEW %1$I.fixture_many AS SELECT g::bigint AS id FROM %1$I.%2$I r CROSS JOIN generate_series(1,1100) g WHERE r.id=1',:'http_schema',:'http_foreign') \gexec
SELECT format('COMMENT ON VIEW %I.fixture_many IS %L',:'http_schema','Rows exceeding the HTTP response limit') \gexec
SELECT format('GRANT SELECT ON %I.fixture_many TO %I',:'http_schema',:'http_role') \gexec

SELECT format('CREATE VIEW %1$I.fixture_many_native AS SELECT g::bigint AS id FROM %1$I.%2$I r CROSS JOIN generate_series(1,1100) g WHERE r.id=1',:'http_schema',:'http_native') \gexec
SELECT format('COMMENT ON VIEW %I.fixture_many_native IS %L',:'http_schema','Rows exceeding the HTTP response limit') \gexec
SELECT format('GRANT SELECT ON %I.fixture_many_native TO %I',:'http_schema',:'http_role') \gexec

SELECT format('CREATE VIEW %1$I.fixture_zones AS SELECT id,stamp AT TIME ZONE ''UTC'' AS instant FROM %1$I.%2$I WHERE id=1',:'http_schema',:'http_foreign') \gexec
SELECT format('COMMENT ON VIEW %I.fixture_zones IS %L',:'http_schema','Timestamp with time zone HTTP reference') \gexec
SELECT format('GRANT SELECT ON %I.fixture_zones TO %I',:'http_schema',:'http_role') \gexec

SELECT format('CREATE VIEW %1$I.fixture_zones_native AS SELECT id,stamp AT TIME ZONE ''UTC'' AS instant FROM %1$I.%2$I WHERE id=1',:'http_schema',:'http_native') \gexec
SELECT format('COMMENT ON VIEW %I.fixture_zones_native IS %L',:'http_schema','Timestamp with time zone HTTP reference') \gexec
SELECT format('GRANT SELECT ON %I.fixture_zones_native TO %I',:'http_schema',:'http_role') \gexec
