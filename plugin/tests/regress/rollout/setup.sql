-- A pre-plugin API with durable application rows and nonstandard serving grants.
CREATE SCHEMA api;
CREATE SCHEMA data_proxy;
CREATE SCHEMA plugin_rollout;
CREATE ROLE rollout_request NOLOGIN;
CREATE ROLE rollout_auditor NOLOGIN;
CREATE TABLE data_proxy.application_rows(id bigint PRIMARY KEY,payload jsonb);
INSERT INTO data_proxy.application_rows VALUES (1,'{"city":"Rio"}'),(2,'[1,null]'),(3,NULL);
CREATE TABLE api.keep_data(id bigint PRIMARY KEY,value text);
INSERT INTO api.keep_data VALUES (1,'must survive rollback');
CREATE FUNCTION api.rows_fn() RETURNS TABLE(id bigint,payload text)
LANGUAGE sql STABLE SECURITY DEFINER SET search_path=pg_catalog AS $$
  SELECT id,payload::text FROM data_proxy.application_rows
$$;
REVOKE ALL ON FUNCTION api.rows_fn() FROM public;
GRANT EXECUTE ON FUNCTION api.rows_fn() TO rollout_request,rollout_auditor;
CREATE VIEW api.rows AS SELECT id,payload::jsonb AS payload FROM api.rows_fn();
GRANT USAGE ON SCHEMA api,data_proxy TO rollout_request,rollout_auditor;
GRANT SELECT ON api.rows TO rollout_request;
GRANT SELECT ON api.rows TO rollout_auditor WITH GRANT OPTION;

-- Unrelated foreign tables must survive the selected-wrapper rollback SQL.
CREATE FOREIGN DATA WRAPPER rollout_unrelated;
CREATE SERVER rollout_unrelated FOREIGN DATA WRAPPER rollout_unrelated;
CREATE FOREIGN TABLE api.unrelated(id bigint) SERVER rollout_unrelated;

-- Compare semantic ACL entries, not ACL array order or relation OIDs.
CREATE FUNCTION plugin_rollout.snapshot() RETURNS jsonb
LANGUAGE sql STABLE SET search_path=pg_catalog AS $$
  SELECT jsonb_build_object(
    'rows',(SELECT jsonb_agg(to_jsonb(r) ORDER BY id) FROM api.rows r),
    'application',(SELECT jsonb_agg(to_jsonb(r) ORDER BY id) FROM data_proxy.application_rows r),
    'keep_data',(SELECT jsonb_agg(to_jsonb(r) ORDER BY id) FROM api.keep_data r),
    'owner',(SELECT relowner::regrole::text FROM pg_class WHERE oid='api.rows'::regclass),
    'reader',(SELECT jsonb_build_object(
        'owner',p.proowner::regrole::text,'definer',p.prosecdef,'volatility',p.provolatile,'config',p.proconfig,
        'acl',(SELECT jsonb_agg(jsonb_build_array(coalesce(g.rolname,'PUBLIC'),coalesce(r.rolname,'PUBLIC'),a.privilege_type,a.is_grantable)
          ORDER BY g.rolname,r.rolname,a.privilege_type,a.is_grantable)
          FROM aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a
          LEFT JOIN pg_roles g ON a.grantor=g.oid LEFT JOIN pg_roles r ON a.grantee=r.oid))
      FROM pg_proc p WHERE p.oid = CASE
        WHEN (SELECT relkind FROM pg_class WHERE oid='api.rows'::regclass)='f'
          THEN to_regprocedure('data_proxy.rollout_read(jsonb)') ELSE to_regprocedure('api.rows_fn()') END),
    'schemas',(SELECT jsonb_agg(jsonb_build_array(nspname,nspacl::text) ORDER BY nspname)
      FROM pg_namespace WHERE nspname IN ('api','data_proxy')),
    'acl',(SELECT jsonb_agg(jsonb_build_array(
        coalesce(g.rolname,'PUBLIC'),coalesce(r.rolname,'PUBLIC'),a.privilege_type,a.is_grantable)
        ORDER BY g.rolname,r.rolname,a.privilege_type,a.is_grantable)
      FROM pg_class c CROSS JOIN LATERAL aclexplode(coalesce(c.relacl,acldefault('r',c.relowner))) a
      LEFT JOIN pg_roles g ON a.grantor=g.oid LEFT JOIN pg_roles r ON a.grantee=r.oid
      WHERE c.oid='api.rows'::regclass)
  )
$$;
