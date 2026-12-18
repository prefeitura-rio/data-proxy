-- Replace the previous serving objects atomically. The runtime supports only backends.
BEGIN;
DROP VIEW api.rows;
DROP FUNCTION api.rows_fn();
CREATE FUNCTION backends.rollout_read(jsonb) RETURNS SETOF record
LANGUAGE sql STABLE SET search_path = pg_catalog AS $$
  SELECT id, payload FROM data_proxy.application_rows
$$;
REVOKE ALL ON FUNCTION backends.rollout_read(jsonb) FROM PUBLIC;
CREATE SERVER rollout_plugin FOREIGN DATA WRAPPER pg_data_proxy;
CREATE FOREIGN TABLE api.rows(id bigint, payload jsonb)
SERVER rollout_plugin OPTIONS (backends 'rollout_read');
SELECT data_proxy.sdk_bind('api.rows', 'backends.rollout_read(jsonb)');
GRANT SELECT ON api.rows TO rollout_request;
GRANT SELECT ON api.rows TO rollout_auditor WITH GRANT OPTION;
DO $$ BEGIN
  IF has_function_privilege('rollout_request', 'backends.rollout_read(jsonb)', 'EXECUTE')
    OR has_function_privilege('rollout_auditor', 'backends.rollout_read(jsonb)', 'EXECUTE') THEN
    RAISE EXCEPTION 'request roles gained direct backend execution';
  END IF;
END $$;
CREATE FOREIGN TABLE api.alpha(id bigint, payload jsonb)
SERVER rollout_plugin OPTIONS (backends 'rollout_read');
SELECT data_proxy.sdk_bind('api.alpha', 'backends.rollout_read(jsonb)');
CREATE SCHEMA rollout_other_scope;
CREATE FOREIGN TABLE rollout_other_scope.kept(id bigint, payload jsonb)
SERVER rollout_plugin OPTIONS (backends 'rollout_read');
SELECT data_proxy.sdk_bind('rollout_other_scope.kept', 'backends.rollout_read(jsonb)');
COMMIT;
