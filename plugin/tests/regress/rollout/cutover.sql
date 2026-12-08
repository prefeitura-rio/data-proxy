-- Replace only the serving layer, then restore its intended custom grants.
BEGIN;
DROP VIEW api.rows;
DROP FUNCTION api.rows_fn();
CREATE FUNCTION data_proxy.rollout_read(jsonb) RETURNS TABLE(id bigint,payload text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog AS $$
  SELECT id,payload::text FROM data_proxy.application_rows
$$;
REVOKE ALL ON FUNCTION data_proxy.rollout_read(jsonb) FROM public;
GRANT EXECUTE ON FUNCTION data_proxy.rollout_read(jsonb) TO rollout_request,rollout_auditor;
CREATE SERVER rollout_plugin FOREIGN DATA WRAPPER pg_data_proxy;
CREATE FOREIGN TABLE api.rows(id bigint,payload jsonb)
SERVER rollout_plugin OPTIONS(read_function 'data_proxy.rollout_read');
GRANT SELECT ON api.rows TO rollout_request;
GRANT SELECT ON api.rows TO rollout_auditor WITH GRANT OPTION;
-- Verify that a later dependency failure rolls back an earlier successful DROP.
CREATE FOREIGN TABLE api.alpha(id bigint,payload jsonb)
SERVER rollout_plugin OPTIONS(read_function 'data_proxy.rollout_read');
-- The schema selector must not remove another schema's foreign relations.
CREATE SCHEMA rollout_other_scope;
CREATE FOREIGN TABLE rollout_other_scope.kept(id bigint,payload jsonb)
SERVER rollout_plugin OPTIONS(read_function 'data_proxy.rollout_read');
COMMIT;
