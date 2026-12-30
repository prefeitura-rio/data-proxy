-- The SDK cases use native PostgreSQL metadata and registered SQL backends.
-- Application cases exercise the production access function, migrations and DuckLake.
SET client_min_messages = warning;
CREATE SCHEMA IF NOT EXISTS backends;
CREATE TABLE IF NOT EXISTS data_proxy.backends (
  name text PRIMARY KEY, handler regprocedure NOT NULL,
  protocol integer NOT NULL DEFAULT 1, enabled boolean NOT NULL DEFAULT true,
  capabilities jsonb NOT NULL DEFAULT '{}', options jsonb NOT NULL DEFAULT '{}'
);
CREATE TABLE IF NOT EXISTS data_proxy.meta (
  schema_name text NOT NULL, table_name text NOT NULL, source_table text NOT NULL,
  settings jsonb NOT NULL DEFAULT '{}',
  PRIMARY KEY (schema_name, table_name)
);
REVOKE ALL ON data_proxy.backends, data_proxy.meta FROM PUBLIC;

CREATE OR REPLACE FUNCTION data_proxy.access(target regclass)
RETURNS TABLE(source text, include jsonb, exclude jsonb, policy jsonb, backend text, reference text)
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp AS $$
DECLARE subject text; entry text;
BEGIN
  subject := nullif(current_setting('request.jwt.claims', true), '')::jsonb ->> 'sub';
  IF subject IS NULL OR subject IN ('none', 'denied') THEN RETURN; END IF;
  SELECT o.option_value INTO STRICT entry FROM pg_foreign_table t,
    LATERAL pg_options_to_table(t.ftoptions) o WHERE t.ftrelid = target AND o.option_name = 'backends';
  RETURN QUERY SELECT entry, '[{"type":"all"}]'::jsonb, '[]'::jsonb,
    '{"all":true}'::jsonb, entry, target::text;
END $$;
REVOKE ALL ON FUNCTION data_proxy.access(regclass) FROM PUBLIC;

DO $fixture$
DECLARE definition text;
BEGIN
  definition := substring(pg_read_file(current_setting('test.plugin_root') ||
    '/migrations/console/00057_backend_read_path.sql')
    FROM '(?s)CREATE FUNCTION data_proxy[.]backend_requests.*?\$requests\$;');
  EXECUTE replace(definition, 'CREATE FUNCTION', 'CREATE OR REPLACE FUNCTION');
END
$fixture$;
REVOKE ALL ON FUNCTION data_proxy.backend_requests(regclass) FROM PUBLIC;

CREATE OR REPLACE FUNCTION data_proxy.sdk_bind(target regclass, implementation regprocedure) RETURNS void
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE entry text;
BEGIN
  SELECT o.option_value INTO STRICT entry FROM pg_foreign_table t,
    LATERAL pg_options_to_table(t.ftoptions) o WHERE t.ftrelid = target AND o.option_name = 'backends';
  INSERT INTO data_proxy.backends(name, handler) VALUES (entry, implementation)
    ON CONFLICT (name) DO UPDATE SET handler = excluded.handler, enabled = true;
  INSERT INTO data_proxy.meta(schema_name,table_name,source_table) SELECT n.nspname, c.relname, target::text
    FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.oid = target
    ON CONFLICT (schema_name, table_name) DO UPDATE SET source_table = excluded.source_table;
END $$;
REVOKE ALL ON FUNCTION data_proxy.sdk_bind(regclass, regprocedure) FROM PUBLIC;
CREATE TABLE IF NOT EXISTS data_proxy.sdk_requests(tag text PRIMARY KEY, request jsonb NOT NULL);
REVOKE ALL ON data_proxy.sdk_requests FROM PUBLIC;
CREATE OR REPLACE FUNCTION data_proxy.sdk_capture(label text, value jsonb) RETURNS void
LANGUAGE plpgsql VOLATILE SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  IF value IS NULL THEN DELETE FROM data_proxy.sdk_requests WHERE tag = label;
  ELSE
    INSERT INTO data_proxy.sdk_requests VALUES (label, value)
      ON CONFLICT (tag) DO UPDATE SET request = excluded.request;
  END IF;
END $$;
CREATE OR REPLACE FUNCTION data_proxy.sdk_plain_request(label text) RETURNS jsonb
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE value jsonb;
BEGIN
  SELECT request INTO value FROM data_proxy.sdk_requests WHERE tag = label;
  IF value IS NOT NULL AND (
    value ->> 'version' IS DISTINCT FROM '1' OR value ->> 'operation' IS DISTINCT FROM 'scan'
    OR value -> 'policy' IS DISTINCT FROM '{"all":true}'::jsonb
    OR value ?| ARRAY['predicates','order','order_by','limit','aggregate','aggregates','group_by']
  ) THEN RAISE EXCEPTION 'unexpected plain backend request: %', value; END IF;
  RETURN value;
END $$;
REVOKE ALL ON FUNCTION data_proxy.sdk_capture(text, jsonb), data_proxy.sdk_plain_request(text) FROM PUBLIC;
SET request.jwt.claims = '{"sub":"all"}';
