-- Set fixture claims and permissions without replacing production access logic.
CREATE FUNCTION plugin_test.authenticate(
  subject text,
  role_name text DEFAULT 'dp_api',
  project text DEFAULT 'default',
  scopes text DEFAULT ',default__plugin,'
) RETURNS void LANGUAGE plpgsql AS $$
BEGIN
  PERFORM set_config('app.claim_sub', subject, false);
  PERFORM set_config('rbac.project', project, false);
  PERFORM set_config('app.claim_project', project, false);
  PERFORM set_config('rbac.schemas',
    string_to_array(trim(BOTH ',' FROM scopes), ',')::text, false);
  PERFORM set_config('app.claim_role', role_name, false);
  PERFORM set_config('rbac.permissions',
    coalesce((SELECT permissions::text FROM rbac.roles WHERE name = role_name), ''), false);
END
$$;
GRANT EXECUTE ON FUNCTION plugin_test.authenticate(text, text, text, text) TO "user";
