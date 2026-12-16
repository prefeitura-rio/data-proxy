\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages = warning;
CREATE FUNCTION backends.registry_test(jsonb) RETURNS SETOF record LANGUAGE plpgsql STABLE AS $$
BEGIN RETURN QUERY SELECT 1::bigint AS id; END $$;
CREATE FUNCTION public.registry_wrong_schema(jsonb) RETURNS SETOF record LANGUAGE plpgsql STABLE AS $$
BEGIN RETURN QUERY SELECT 1::bigint AS id; END $$;
CREATE FUNCTION backends.registry_volatile(jsonb) RETURNS SETOF record LANGUAGE plpgsql VOLATILE AS $$
BEGIN RETURN QUERY SELECT 1::bigint AS id; END $$;
CREATE FUNCTION backends.registry_scalar(jsonb) RETURNS bigint LANGUAGE sql STABLE AS 'SELECT 1::bigint';
CREATE FUNCTION backends.registry_wrong_arg(text) RETURNS SETOF record LANGUAGE plpgsql STABLE AS $$
BEGIN RETURN QUERY SELECT 1::bigint AS id; END $$;
CREATE ROLE backend_test_owner;
CREATE FUNCTION backends.registry_wrong_owner(jsonb) RETURNS SETOF record LANGUAGE plpgsql STABLE AS $$
BEGIN RETURN QUERY SELECT 1::bigint AS id; END $$;
ALTER FUNCTION backends.registry_wrong_owner(jsonb) OWNER TO backend_test_owner;

DO $$
DECLARE command text; refused boolean;
BEGIN
  FOREACH command IN ARRAY ARRAY[
    $q$SELECT backends.register('bad', 'public.registry_wrong_schema(jsonb)', 1, '{}', '{}')$q$,
    $q$SELECT backends.register('bad', 'backends.registry_volatile(jsonb)', 1, '{}', '{}')$q$,
    $q$SELECT backends.register('bad', 'backends.registry_scalar(jsonb)', 1, '{}', '{}')$q$,
    $q$SELECT backends.register('bad', 'backends.registry_wrong_arg(text)', 1, '{}', '{}')$q$,
    $q$SELECT backends.register('bad', 'backends.registry_wrong_owner(jsonb)', 1, '{}', '{}')$q$,
    $q$SELECT backends.register('register', 'backends.registry_test(jsonb)', 1, '{}', '{}')$q$,
    $q$SELECT backends.register('unregister', 'backends.registry_test(jsonb)', 1, '{}', '{}')$q$,
    $q$SELECT backends.register('foo__bar', 'backends.registry_test(jsonb)', 1, '{}', '{}')$q$,
    $q$SELECT backends.register('bad', 'backends.registry_test(jsonb)', 2, '{}', '{}')$q$,
    $q$SELECT backends.register('bad', 'backends.registry_test(jsonb)', 1, '{"sql":true}', '{}')$q$,
    $q$SELECT backends.register('bad', 'backends.registry_test(jsonb)', 1, '{"limit":"yes"}', '{}')$q$,
    $q$SELECT backends.register('bad', 'backends.registry_test(jsonb)', 1, '{"predicates":{"bigint":["execute"]}}', '{}')$q$,
    $q$SELECT backends.register('bad', 'backends.registry_test(jsonb)', 1, '{}', '[]')$q$
  ] LOOP
    refused := false;
    BEGIN EXECUTE command;
    EXCEPTION WHEN invalid_parameter_value THEN refused := true;
    END;
    IF NOT refused THEN RAISE EXCEPTION 'registry accepted %', command; END IF;
  END LOOP;
END $$;
DO $$ BEGIN
  BEGIN
    INSERT INTO data_proxy.backends(name,handler,protocol,capabilities,options)
    VALUES ('foo__bar','backends.registry_test(jsonb)',1,'{}','{}');
    RAISE EXCEPTION 'direct registry insert accepted a helper namespace';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
END $$;
\echo ok - registration checks schema, owner, signature, volatility, protocol and capabilities

SELECT backends.register('registry_test', 'backends.registry_test(jsonb)', 1, '{"limit":true,"predicates":{"bigint":["eq","lt"]}}', '{}');
UPDATE data_proxy.backends SET enabled = FALSE WHERE name = 'registry_test';
SELECT backends.register('registry_test', 'backends.registry_test(jsonb)', 1, '{"limit":true}', '{"table":"orders"}');
DO $$ BEGIN
  IF EXISTS (SELECT FROM data_proxy.backends WHERE name = 'registry_test' AND enabled) THEN
    RAISE EXCEPTION 'registration enabled a disabled backend';
  END IF;
END $$;
UPDATE data_proxy.backends SET enabled = TRUE WHERE name = 'registry_test';
DO $$ BEGIN
  IF NOT EXISTS (SELECT FROM data_proxy.backends WHERE name = 'registry_test' AND enabled AND protocol = 1) THEN
    RAISE EXCEPTION 'registration did not store the backend';
  END IF;
  IF EXISTS (SELECT FROM pg_proc WHERE oid IN ('backends.register(text,regprocedure,integer,jsonb,jsonb)'::regprocedure,
    'backends.unregister(text)'::regprocedure) AND prosecdef) THEN
    RAISE EXCEPTION 'registration must not use SECURITY DEFINER';
  END IF;
  IF has_schema_privilege('dp_api', 'backends', 'USAGE') OR
     has_table_privilege('dp_api', 'data_proxy.backends', 'INSERT,UPDATE,DELETE') THEN
    RAISE EXCEPTION 'request role can configure backends';
  END IF;
END $$;
\echo ok - registration stores a private backend without SECURITY DEFINER

CREATE SERVER registry_api FOREIGN DATA WRAPPER pg_data_proxy;
DO $$
DECLARE backend_list text; refused boolean;
BEGIN
  FOREACH backend_list IN ARRAY ARRAY['', ',registry_test', 'registry_test,', 'registry_test,,duckdb',
    ':other', 'duckdb:', 'duckdb::ducklake', 'bad;SELECT 1'] LOOP
    refused := false;
    BEGIN
      EXECUTE format('CREATE FOREIGN TABLE default__plugin.bad_backend_list(id bigint) SERVER registry_api '
        || 'OPTIONS (backends %L)', backend_list);
    EXCEPTION WHEN invalid_parameter_value THEN refused := true;
    END;
    IF NOT refused THEN RAISE EXCEPTION 'invalid backend list accepted: %', backend_list; END IF;
  END LOOP;
END $$;
CREATE FOREIGN TABLE default__plugin.registry_dependency(id bigint)
SERVER registry_api OPTIONS (backends 'registry_test');
DO $$ BEGIN
  BEGIN
    PERFORM backends.unregister('registry_test');
    RAISE EXCEPTION 'unregister removed a referenced backend';
  EXCEPTION WHEN dependent_objects_still_exist THEN NULL;
  END;
END $$;
-- Count planning-only evaluation. EXPLAIN EXECUTE reuses the plan until the registry invalidates its foreign table.
CREATE SEQUENCE plugin_test.backend_plan_calls;
CREATE FUNCTION plugin_test.backend_plan_probe() RETURNS bigint LANGUAGE plpgsql STABLE AS $$
BEGIN PERFORM nextval('plugin_test.backend_plan_calls'); RETURN 2; END $$;
CREATE TEMP TABLE backend_plan_count(calls bigint);
SET plan_cache_mode = force_generic_plan;
PREPARE registry_plan AS SELECT * FROM default__plugin.registry_dependency LIMIT plugin_test.backend_plan_probe();
EXPLAIN EXECUTE registry_plan;
DO $$ BEGIN
  IF NOT (SELECT is_called FROM plugin_test.backend_plan_calls) THEN
    RAISE EXCEPTION 'planner never evaluated the invalidation probe';
  END IF;
END $$;
INSERT INTO backend_plan_count SELECT last_value FROM plugin_test.backend_plan_calls;
EXPLAIN EXECUTE registry_plan;
DO $$ BEGIN
  IF (SELECT last_value FROM plugin_test.backend_plan_calls) <> (SELECT calls FROM backend_plan_count) THEN
    RAISE EXCEPTION 'EXPLAIN did not reuse the cached plan';
  END IF;
END $$;
UPDATE data_proxy.backends SET enabled = FALSE WHERE name = 'registry_test';
EXPLAIN EXECUTE registry_plan;
DO $$ BEGIN
  IF (SELECT last_value FROM plugin_test.backend_plan_calls) <= (SELECT calls FROM backend_plan_count) THEN
    RAISE EXCEPTION 'registry update retained a cached foreign-table plan';
  END IF;
END $$;
DEALLOCATE registry_plan;
RESET plan_cache_mode;
DROP TABLE backend_plan_count;
DROP FUNCTION plugin_test.backend_plan_probe();
DROP SEQUENCE plugin_test.backend_plan_calls;
\echo ok - a registry write invalidates a cached foreign-table plan
DROP FOREIGN TABLE default__plugin.registry_dependency;
DROP SERVER registry_api;
SELECT backends.unregister('registry_test');
DO $$ BEGIN
  IF EXISTS (SELECT FROM data_proxy.backends WHERE name = 'registry_test') THEN RAISE EXCEPTION 'unregister retained backend'; END IF;
END $$;
\echo ok - unregister refuses a referenced backend and removes an unused backend

DROP FUNCTION backends.registry_wrong_owner(jsonb);
DROP ROLE backend_test_owner;
DROP FUNCTION backends.registry_test(jsonb), public.registry_wrong_schema(jsonb), backends.registry_volatile(jsonb),
  backends.registry_scalar(jsonb), backends.registry_wrong_arg(text);
\o
SELECT 'pg_data_proxy backend registry passed';
