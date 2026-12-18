-- Legacy serving objects for the single-server cutover and rollback regression.
CREATE SCHEMA api;
CREATE SCHEMA IF NOT EXISTS data_proxy;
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
-- The SQL regression compares this snapshot before cutover, after cutover and
-- after rollback.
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

CREATE FUNCTION plugin_rollout.snapshot() RETURNS jsonb
LANGUAGE sql STABLE SET search_path = pg_catalog AS $$
  SELECT jsonb_build_object(
    'rows',        plugin_rollout.rows_of('api.rows'),
    'application', plugin_rollout.rows_of('data_proxy.application_rows'),
    'keep_data',   plugin_rollout.rows_of('api.keep_data'),
    'owner',       (SELECT relowner::regrole::text FROM pg_class WHERE oid = 'api.rows'::regclass),
    'schemas',     (SELECT jsonb_agg(jsonb_build_array(nspname, nspacl::text) ORDER BY nspname)
                    FROM pg_namespace WHERE nspname IN ('api', 'data_proxy')),
    'acl',         (SELECT plugin_rollout.acl_of(c.relacl, acldefault('r', c.relowner))
                    FROM pg_class c WHERE c.oid = 'api.rows'::regclass)
  )
$$;
