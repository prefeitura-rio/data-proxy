DO $$
DECLARE relation record;
BEGIN
  FOR relation IN
    SELECT tablename
    FROM pg_tables
    WHERE schemaname = '{{ schema }}'
  LOOP
    EXECUTE format('DROP TABLE IF EXISTS %I.%I CASCADE', '{{ schema }}', relation.tablename);
  END LOOP;
  DELETE FROM access.policies;
END;
$$;

DO $$
BEGIN
  IF to_regclass('config.schemas') IS NOT NULL THEN
    DELETE FROM config.tables WHERE schema = '{{ new_schema }}';
    DELETE FROM config.schemas WHERE name = '{{ new_schema }}';
  END IF;
END;
$$;

DROP SCHEMA IF EXISTS {{ new_schema }} CASCADE;

DO $$
BEGIN
  IF to_regclass('data_proxy.state') IS NOT NULL THEN
    DELETE FROM data_proxy.state;
  END IF;
  IF to_regclass('syncs.error_log') IS NOT NULL THEN
    DELETE FROM syncs.error_log;
  END IF;
  IF to_regclass('syncs.scope') IS NOT NULL THEN
    DELETE FROM syncs.scope;
  END IF;
  IF to_regclass('dbos.workflow_status') IS NOT NULL THEN
    UPDATE dbos.workflow_status
    SET status = 'CANCELLED', error = 'Cancelled before test run', deduplication_id = NULL
    WHERE application_name = 'data-proxy-sync' AND status IN ('PENDING', 'ENQUEUED', 'DELAYED');
  END IF;
END;
$$;
