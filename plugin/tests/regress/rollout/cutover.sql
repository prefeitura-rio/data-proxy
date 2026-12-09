-- =============================================================================
-- rollout/cutover.sql: replace the legacy serving layer with pg_data_proxy.
--
-- Runs on the primary after setup.sql and migration 38. The standby follows by WAL.
-- The step drops only the serving layer (api.rows and api.rows_fn), creates the
-- plugin reader and foreign table, and restores the intended custom grants.
-- It leaves api.keep_data, data_proxy.application_rows and api.unrelated untouched.
--
-- Afterwards the rehearsal requires the same rows, grants, owner and snapshot as before,
-- with api.rows as a foreign table that runs through the private SPI executor.
-- =============================================================================

BEGIN;

-- ==== Replace the legacy objects =============================================

DROP VIEW api.rows;
DROP FUNCTION api.rows_fn();

-- The plugin reader returns the same rows as the legacy function.
CREATE FUNCTION data_proxy.rollout_read(jsonb) RETURNS TABLE(id bigint, payload text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
  SELECT id, payload::text FROM data_proxy.application_rows
$$;
REVOKE ALL ON FUNCTION data_proxy.rollout_read(jsonb) FROM public;
GRANT EXECUTE ON FUNCTION data_proxy.rollout_read(jsonb) TO rollout_request, rollout_auditor;

CREATE SERVER rollout_plugin FOREIGN DATA WRAPPER pg_data_proxy;
CREATE FOREIGN TABLE api.rows(id bigint, payload jsonb)
SERVER rollout_plugin OPTIONS (read_function 'data_proxy.rollout_read');

-- Restore the same custom grants as before the cutover.
GRANT SELECT ON api.rows TO rollout_request;
GRANT SELECT ON api.rows TO rollout_auditor WITH GRANT OPTION;


-- ==== Extra objects for the rollback checks ==================================

-- A second foreign table of the plugin. Rollback drops both in one atomic step, and a
-- later dependency failure must roll back an earlier successful DROP.
CREATE FOREIGN TABLE api.alpha(id bigint, payload jsonb)
SERVER rollout_plugin OPTIONS (read_function 'data_proxy.rollout_read');

-- A foreign table of the plugin in another schema. The rollback selects schemas, so this
-- table must stay.
CREATE SCHEMA rollout_other_scope;
CREATE FOREIGN TABLE rollout_other_scope.kept(id bigint, payload jsonb)
SERVER rollout_plugin OPTIONS (read_function 'data_proxy.rollout_read');

COMMIT;
