-- =============================================================================
-- rollout/setup.sql: the legacy API before the plugin, on a fresh primary.
--
-- Scenario of the rollout rehearsal (`scripts/plugin.nu rollout`):
--   1. setup.sql        builds the legacy serving layer (this file).
--   2. cutover.sql      replaces it with foreign tables of pg_data_proxy.
--   3. drop-foreign-tables.sql  rolls the cutover back.
--   Each step is compared with the snapshot of this file on the primary and on a
--   streaming standby. Rows, grants, owner and execution path must stay the same.
--
-- The legacy layer built here:
--
--   api.rows_fn()               SECURITY DEFINER function that reads data_proxy.application_rows
--   api.rows                    view over api.rows_fn(), the serving relation
--   api.keep_data               a plain table that no step may touch
--   api.unrelated               a foreign table of another wrapper, which rollback must keep
--
-- Roles with nonstandard serving grants:
--   rollout_request   SELECT on api.rows
--   rollout_auditor   SELECT on api.rows WITH GRANT OPTION
-- =============================================================================


-- ==== Schemas, roles and application data ====================================

CREATE SCHEMA api;
CREATE SCHEMA data_proxy;
CREATE SCHEMA plugin_rollout;

CREATE ROLE rollout_request NOLOGIN;
CREATE ROLE rollout_auditor NOLOGIN;

CREATE TABLE data_proxy.application_rows(id bigint PRIMARY KEY, payload jsonb);
INSERT INTO data_proxy.application_rows VALUES
  (1, '{"city":"Rio"}'),
  (2, '[1,null]'),
  (3, NULL);

-- Data that must survive every step.
CREATE TABLE api.keep_data(id bigint PRIMARY KEY, value text);
INSERT INTO api.keep_data VALUES (1, 'must survive rollback');


-- ==== The legacy serving layer ===============================================

CREATE FUNCTION api.rows_fn() RETURNS TABLE(id bigint, payload text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path = pg_catalog AS $$
  SELECT id, payload::text FROM data_proxy.application_rows
$$;
REVOKE ALL ON FUNCTION api.rows_fn() FROM public;
GRANT EXECUTE ON FUNCTION api.rows_fn() TO rollout_request, rollout_auditor;

CREATE VIEW api.rows AS
SELECT id, payload::jsonb AS payload FROM api.rows_fn();

GRANT USAGE ON SCHEMA api, data_proxy TO rollout_request, rollout_auditor;
GRANT SELECT ON api.rows TO rollout_request;
GRANT SELECT ON api.rows TO rollout_auditor WITH GRANT OPTION;


-- ==== A foreign table that is not ours =======================================

-- Unrelated foreign tables must survive the selected-wrapper rollback SQL.
CREATE FOREIGN DATA WRAPPER rollout_unrelated;
CREATE SERVER rollout_unrelated FOREIGN DATA WRAPPER rollout_unrelated;
CREATE FOREIGN TABLE api.unrelated(id bigint) SERVER rollout_unrelated;


-- ==== The snapshot that every step must reproduce ============================
-- plugin_rollout.snapshot() returns one jsonb value. `scripts/plugin.nu` compares it
-- before the cutover, after the cutover and after the rollback.
-- It compares semantic ACL entries, not the order of ACL arrays and not relation OIDs.

-- The semantic ACL of an object: [grantor, grantee, privilege, grantable], sorted.
-- p_default is the ACL that PostgreSQL assumes when the object has none.
CREATE FUNCTION plugin_rollout.acl_of(p_acl aclitem[], p_default aclitem[]) RETURNS jsonb
LANGUAGE sql STABLE SET search_path = pg_catalog AS $$
  SELECT jsonb_agg(
    jsonb_build_array(
      coalesce(g.rolname, 'PUBLIC'),
      coalesce(r.rolname, 'PUBLIC'),
      a.privilege_type,
      a.is_grantable)
    ORDER BY g.rolname, r.rolname, a.privilege_type, a.is_grantable)
  FROM aclexplode(coalesce(p_acl, p_default)) a
  LEFT JOIN pg_roles g ON a.grantor = g.oid
  LEFT JOIN pg_roles r ON a.grantee = r.oid
$$;

-- The data of a table as sorted JSON, so that a changed row shows in the snapshot.
CREATE FUNCTION plugin_rollout.rows_of(p_table regclass) RETURNS jsonb
LANGUAGE plpgsql STABLE AS $$
DECLARE result jsonb;
BEGIN
  EXECUTE format('SELECT jsonb_agg(to_jsonb(r) ORDER BY id) FROM %s r', p_table) INTO result;
  RETURN result;
END
$$;

-- The reader function of the serving relation: the legacy function while api.rows is
-- a view, and the plugin reader once api.rows is a foreign table (relkind 'f').
CREATE FUNCTION plugin_rollout.reader_of_rows() RETURNS jsonb
LANGUAGE sql STABLE SET search_path = pg_catalog AS $$
  SELECT jsonb_build_object(
    'owner',      p.proowner::regrole::text,
    'definer',    p.prosecdef,
    'volatility', p.provolatile,
    'config',     p.proconfig,
    'acl',        plugin_rollout.acl_of(p.proacl, acldefault('f', p.proowner)))
  FROM pg_proc p
  WHERE p.oid = CASE
    WHEN (SELECT relkind FROM pg_class WHERE oid = 'api.rows'::regclass) = 'f'
      THEN to_regprocedure('data_proxy.rollout_read(jsonb)')
    ELSE to_regprocedure('api.rows_fn()')
  END
$$;

CREATE FUNCTION plugin_rollout.snapshot() RETURNS jsonb
LANGUAGE sql STABLE SET search_path = pg_catalog AS $$
  SELECT jsonb_build_object(
    'rows',        plugin_rollout.rows_of('api.rows'),
    'application', plugin_rollout.rows_of('data_proxy.application_rows'),
    'keep_data',   plugin_rollout.rows_of('api.keep_data'),
    'owner',       (SELECT relowner::regrole::text FROM pg_class WHERE oid = 'api.rows'::regclass),
    'reader',      plugin_rollout.reader_of_rows(),
    'schemas',     (SELECT jsonb_agg(jsonb_build_array(nspname, nspacl::text) ORDER BY nspname)
                    FROM pg_namespace WHERE nspname IN ('api', 'data_proxy')),
    'acl',         (SELECT plugin_rollout.acl_of(c.relacl, acldefault('r', c.relowner))
                    FROM pg_class c WHERE c.oid = 'api.rows'::regclass)
  )
$$;
