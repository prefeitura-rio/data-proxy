\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages = warning;
INSERT INTO config.schemas(project, short_name) VALUES ('default', 'backend_cfg');
INSERT INTO config.tables(name, schema, strategy, backends)
VALUES ('p.d.orders', 'default__backend_cfg', 'partitioned', '[{"backend":"crm","reference":"orders"}]');
DO $$ DECLARE body jsonb; BEGIN
  body := schemas.export() -> 'projects' -> 'default' -> 'schemas' -> 'backend_cfg';
  IF body -> 'source' ->> 'type' <> 'bigquery'
    OR body -> 'tables' -> 0 -> 'backends' <> '[{"backend":"crm","reference":"orders"}]'::jsonb
    OR body -> 'tables' -> 0 ? 'fallback' THEN
    RAISE EXCEPTION 'backend export changed ingestion or retained fallback: %', body;
  END IF;
  BEGIN
    UPDATE config.tables SET strategy = 'full', n = 4 WHERE name = 'p.d.orders';
    RAISE EXCEPTION 'a full table accepted a partition window';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  BEGIN
    UPDATE config.tables SET backends = '[]' WHERE name = 'p.d.orders';
    RAISE EXCEPTION 'empty backend list accepted';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  BEGIN
    UPDATE config.tables SET backends = '[{"backend":"foo__bar"}]' WHERE name = 'p.d.orders';
    RAISE EXCEPTION 'backend configuration accepted a helper namespace';
  EXCEPTION WHEN check_violation THEN NULL;
  END;
  UPDATE config.tables SET backends = '[{"backend":"crm","source":"orders"}]' WHERE name = 'p.d.orders';
  IF (SELECT backends -> 0 ->> 'source' FROM config.tables WHERE name='p.d.orders') IS DISTINCT FROM 'orders' THEN
    RAISE EXCEPTION 'generic backend source was discarded';
  END IF;
END $$;
SELECT plugin_test.authenticate('all', 'dp_admin');
DO $$ BEGIN
  BEGIN
    PERFORM schemas.import('{"projects":{"default":{"schemas":{"backend_cfg":{"tables":[{"name":"p.d.orders","strategy":"partitioned","fallback":true}]}}}}}');
    RAISE EXCEPTION 'import accepted the removed fallback flag';
  EXCEPTION WHEN invalid_parameter_value THEN NULL;
  END;
END $$;
SELECT schemas.import('{"projects":{"default":{"schemas":{"backend_cfg":{"source":{"type":"bigquery"},"tables":[{"name":"p.d.orders","strategy":"partitioned","backends":[{"backend":"duckdb","source":"ducklake","coverage":"synced"},{"backend":"duckdb","source":"bigquery","reference":"p.d.orders"}]}]}}}}}');
DO $$ BEGIN
  IF (SELECT backends -> 1 ->> 'reference' FROM config.tables WHERE name = 'p.d.orders') <> 'p.d.orders' THEN
    RAISE EXCEPTION 'import discarded the backend reference';
  END IF;
END $$;
SELECT plugin_test.authenticate('all', 'dp_admin', 'default', ',default__backend_cfg,');
SET ROLE dp_admin;
SELECT schemas.import('{"projects":{"default":{"schemas":{"backend_cfg":{"tables":[{"name":"p.d.orders","strategy":"partitioned","backends":[{"backend":"crm","reference":"orders"}]}]}}}}}');
RESET ROLE;
DELETE FROM config.tables WHERE name = 'p.d.orders';
DELETE FROM config.schemas WHERE short_name = 'backend_cfg';
\o
SELECT 'pg_data_proxy backend configuration passed';
