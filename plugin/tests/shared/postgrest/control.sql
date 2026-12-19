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
