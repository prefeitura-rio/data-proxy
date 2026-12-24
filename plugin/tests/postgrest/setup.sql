-- Compare a DuckLake foreign table with a native twin under the same subjects.
-- The production access function and PostgREST request hook remain unchanged.
SELECT plugin_test.publish('http_rows');
CREATE TABLE default__plugin.http_reference AS SELECT * FROM plugin_test.reference;
-- Mirror DuckLake's DECIMAL(18,2), including the scale of zero in text output.
ALTER TABLE default__plugin.http_reference ALTER COLUMN amount TYPE numeric(18,2);
COMMENT ON TABLE default__plugin.http_reference IS 'Native reference rows for DuckDB HTTP tests';
ALTER TABLE default__plugin.http_reference ENABLE ROW LEVEL SECURITY;
CREATE POLICY visible_rows ON default__plugin.http_reference USING (
    current_setting('app.claim_sub', true) = 'all'
    OR (current_setting('app.claim_sub', true) = 'restricted' AND id = 1)
);
COMMENT ON POLICY visible_rows ON default__plugin.http_reference IS 'Limit native reference rows by fixture subject';
GRANT SELECT ON default__plugin.http_reference TO "user";

-- The HTTP authenticator cannot assume fixture-loader or control roles.
SELECT 'CREATE ROLE http_authenticator LOGIN NOINHERIT' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname='http_authenticator') \gexec
SELECT 'CREATE ROLE http_ungranted NOLOGIN' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname='http_ungranted') \gexec
SELECT 'CREATE ROLE http_authenticated NOLOGIN' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname='http_authenticated') \gexec
SELECT format('GRANT %I TO http_authenticated',:'http_role') \gexec
SELECT format('GRANT %I, http_authenticated TO http_authenticator',:'http_role') \gexec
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

CREATE SCHEMA http_control;
REVOKE ALL ON SCHEMA http_control FROM PUBLIC;
COMMENT ON SCHEMA http_control IS 'Private HTTP fixture control functions';
CREATE FUNCTION http_control.pre_request() RETURNS void LANGUAGE plpgsql SET search_path = pg_catalog AS $$
BEGIN
  IF nullif(current_setting('request.jwt.claims',true),'')::jsonb ->> 'sub' = 'disabled' THEN
    RAISE EXCEPTION 'disabled fixture subject' USING ERRCODE = '42501';
  END IF;
  IF to_regprocedure('postgrest.pre_request()') IS NOT NULL THEN
    PERFORM postgrest.pre_request();
  END IF;
END $$;
COMMENT ON FUNCTION http_control.pre_request() IS 'Reject disabled fixture identities before production hook';
REVOKE ALL ON FUNCTION http_control.pre_request() FROM PUBLIC;
SELECT format('GRANT USAGE ON SCHEMA http_control TO %I',:'http_role') \gexec
SELECT format('GRANT EXECUTE ON FUNCTION http_control.pre_request() TO %I',:'http_role') \gexec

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

-- Administrative controls exist only in disposable HTTP fixture databases.
SELECT 'CREATE ROLE http_controller NOLOGIN' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname='http_controller') \gexec
SELECT 'CREATE ROLE http_control_authenticator LOGIN NOINHERIT' WHERE NOT EXISTS (SELECT FROM pg_roles WHERE rolname='http_control_authenticator') \gexec
GRANT http_controller TO http_control_authenticator;
GRANT USAGE ON SCHEMA http_control TO http_controller;
ALTER TABLE http_control.settings ADD COLUMN timeout_before text;
UPDATE http_control.settings SET timeout_before = coalesce((
  SELECT substring(setting FROM length('statement_timeout=')+1)
  FROM pg_roles r CROSS JOIN LATERAL unnest(r.rolconfig) setting
  WHERE r.rolname = request_role AND setting LIKE 'statement_timeout=%'
),'0');

CREATE FUNCTION http_control.change(operation text) RETURNS void
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
DECLARE s record; definition jsonb; declarations jsonb; handler regprocedure; server_name text; entry text; backend_pid integer;
BEGIN
  SELECT * INTO STRICT s FROM http_control.settings;
  CASE operation
  WHEN 'publish' THEN
    IF to_regprocedure('data_proxy.publish(text,text,jsonb)') IS NOT NULL THEN
      SELECT jsonb_agg(jsonb_build_object('name',a.attname,'type',format_type(a.atttypid,NULL),
        'source_type',(SELECT option_value FROM pg_options_to_table(a.attfdwoptions) WHERE option_name='source_type')) ORDER BY a.attnum)
      INTO declarations FROM pg_attribute a
      WHERE a.attrelid = format('%I.%I',s.schema_name,s.foreign_name)::regclass AND a.attnum > 0 AND NOT a.attisdropped;
      SELECT jsonb_build_object('source',m.source_table,'scope',m.scope_path,'claim',m.claim_setting,
        'settings',m.settings,'rls',m.rls_mappings,'backends',m.backends,'columns',declarations)
      INTO definition FROM data_proxy.meta m WHERE m.schema_name = s.schema_name AND m.table_name = s.foreign_name;
      PERFORM data_proxy.publish(s.schema_name,'fixture_reload',definition);
    ELSE
      SELECT fs.srvname,o.option_value INTO server_name,entry FROM pg_foreign_table f
        JOIN pg_foreign_server fs ON fs.oid = f.ftserver
        CROSS JOIN LATERAL pg_options_to_table(f.ftoptions) o
        WHERE f.ftrelid = format('%I.%I',s.schema_name,s.foreign_name)::regclass AND o.option_name='backends';
      EXECUTE format('CREATE FOREIGN TABLE %1$I.fixture_reload (LIKE %1$I.%2$I INCLUDING ALL) SERVER %3$I OPTIONS(backends %4$L,rows ''1000'')',
        s.schema_name,s.foreign_name,server_name,entry);
      SELECT b.handler INTO STRICT handler FROM data_proxy.backends b WHERE b.name = entry;
      PERFORM data_proxy.sdk_bind(format('%I.fixture_reload',s.schema_name)::regclass,handler);
    END IF;
    EXECUTE format('GRANT SELECT ON %I.fixture_reload TO %I',s.schema_name,s.request_role);
    EXECUTE format('COMMENT ON FOREIGN TABLE %I.fixture_reload IS %L',s.schema_name,'Reload generation one');
  WHEN 'evolve' THEN
    EXECUTE format($ddl$
      CREATE FUNCTION %1$I.fixture_reload_parent(%1$I.fixture_reload) RETURNS SETOF %1$I.fixture_parents
      LANGUAGE sql STABLE ROWS 1 AS $body$ SELECT * FROM %1$I.fixture_parents WHERE id = $1.id $body$
    $ddl$,s.schema_name);
    EXECUTE format('COMMENT ON FUNCTION %1$I.fixture_reload_parent(%1$I.fixture_reload) IS %2$L',s.schema_name,'Relationship added after HTTP startup');
    EXECUTE format('COMMENT ON FOREIGN TABLE %I.fixture_reload IS %L',s.schema_name,'Reload generation two');
    EXECUTE format('GRANT EXECUTE ON FUNCTION %1$I.fixture_reload_parent(%1$I.fixture_reload) TO %2$I',s.schema_name,s.request_role);
  WHEN 'drop' THEN
    EXECUTE format('DROP FOREIGN TABLE %I.fixture_reload CASCADE',s.schema_name);
    DELETE FROM data_proxy.meta WHERE schema_name=s.schema_name AND table_name='fixture_reload';
  WHEN 'timeout' THEN
    EXECUTE format('ALTER ROLE %I SET statement_timeout = ''50ms''',s.request_role);
  WHEN 'reset' THEN
    EXECUTE format('ALTER ROLE %I SET statement_timeout = %L',s.request_role,s.timeout_before);
  WHEN 'hold' THEN
    PERFORM pg_advisory_lock(92403);
  WHEN 'release' THEN
    PERFORM pg_advisory_unlock(92403);
  WHEN 'break_cache' THEN
    ALTER ROLE http_authenticator SET statement_timeout = '10ms';
  WHEN 'repair_cache' THEN
    ALTER ROLE http_authenticator RESET statement_timeout;
  ELSE
    RAISE EXCEPTION 'unknown fixture operation' USING ERRCODE = '22023';
  END CASE;
  IF operation IN ('break_cache','repair_cache') THEN
    FOR backend_pid IN SELECT pid FROM pg_stat_activity WHERE datname=current_database() AND usename='http_authenticator' LOOP
      PERFORM pg_terminate_backend(backend_pid);
    END LOOP;
  END IF;
  IF operation IN ('timeout','reset') THEN PERFORM pg_notify('pgrst','reload config');
  ELSIF operation NOT IN ('hold','release') THEN PERFORM pg_notify('pgrst','reload schema'); END IF;
END $$;
COMMENT ON FUNCTION http_control.change(text) IS 'Mutate fixed HTTP fixtures and notify schema listener';
REVOKE ALL ON FUNCTION http_control.change(text) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION http_control.change(text) TO http_controller;

CREATE FUNCTION http_control.listener() RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
  SELECT EXISTS (SELECT FROM pg_stat_activity WHERE datname=current_database() AND usename='http_authenticator' AND query LIKE 'LISTEN%')
$$;
COMMENT ON FUNCTION http_control.listener() IS 'Whether the HTTP schema listener exists';
REVOKE ALL ON FUNCTION http_control.listener() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION http_control.listener() TO http_controller;

SELECT format($ddl$
  CREATE FUNCTION %I.fixture_delay() RETURNS integer LANGUAGE plpgsql AS $body$
  BEGIN PERFORM pg_sleep(1); RETURN 1; END $body$
$ddl$,:'http_schema') \gexec
SELECT format('COMMENT ON FUNCTION %I.fixture_delay() IS %L',:'http_schema','Workload for HTTP role timeout changes') \gexec
SELECT format('GRANT EXECUTE ON FUNCTION %I.fixture_delay() TO %I',:'http_schema',:'http_role') \gexec

CREATE FUNCTION http_control.waiting() RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
  SELECT EXISTS (SELECT FROM pg_stat_activity WHERE datname=current_database() AND usename='http_authenticator'
    AND wait_event_type='Lock' AND wait_event='advisory' AND query LIKE '%fixture_wait%')
$$;
COMMENT ON FUNCTION http_control.waiting() IS 'Whether a serving connection waits for fixture lock';
REVOKE ALL ON FUNCTION http_control.waiting() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION http_control.waiting() TO http_controller;
CREATE FUNCTION http_control.held() RETURNS boolean
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
  SELECT EXISTS (SELECT FROM pg_locks l JOIN pg_stat_activity a ON a.pid=l.pid
    WHERE a.datname=current_database() AND a.usename='http_control_authenticator'
      AND l.locktype='advisory' AND l.classid=0 AND l.objid=92403 AND l.granted)
$$;
COMMENT ON FUNCTION http_control.held() IS 'Whether the private controller owns the fixture lock';
REVOKE ALL ON FUNCTION http_control.held() FROM PUBLIC;
GRANT EXECUTE ON FUNCTION http_control.held() TO http_controller;
SELECT format($ddl$
  CREATE FUNCTION %I.fixture_wait() RETURNS integer LANGUAGE plpgsql SET statement_timeout = '10s' AS $body$
  BEGIN PERFORM pg_advisory_xact_lock(92403); RETURN 1; END $body$
$ddl$,:'http_schema') \gexec
SELECT format('COMMENT ON FUNCTION %I.fixture_wait() IS %L',:'http_schema','Controlled workload for HTTP pool exhaustion') \gexec
SELECT format('GRANT EXECUTE ON FUNCTION %I.fixture_wait() TO %I',:'http_schema',:'http_role') \gexec
