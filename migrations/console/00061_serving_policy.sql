-- +goose Up
-- squawk-ignore-file ban-drop-function
-- The branch owns these private functions. Goose removes them atomically during rollback.
-- +goose StatementBegin
CREATE FUNCTION access.policy(
    p_schema text, p_scope text, p_subject text, p_mappings jsonb
)
RETURNS jsonb LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp AS $$
DECLARE v_policy jsonb;
BEGIN
  IF rbac.whole(p_schema) OR EXISTS (
    SELECT FROM access.policies p
    WHERE p.subject = p_subject AND access.covers(p.scope, p_scope)
      AND p.unit_type = '*' AND p.unit_id = '*'
  ) THEN
    v_policy := '{"all": true}';
  ELSE
    SELECT CASE WHEN count(*) > 0 THEN jsonb_build_object('any_of', jsonb_agg(g.rules ORDER BY g.key)) END
    INTO v_policy
    FROM (
      SELECT r.key, jsonb_build_object('all_of', jsonb_agg(r.rule ORDER BY r.col, r.ut)) AS rules
      FROM (
        SELECT
          m.key, m.col, m.ut,
          jsonb_build_object('column', m.col, 'type', m.ty)
            || CASE WHEN a.units IS NOT NULL THEN jsonb_build_object('values', a.units) ELSE '{}' END
            || CASE WHEN a.ranges IS NOT NULL THEN jsonb_build_object('ranges', a.ranges) ELSE '{}' END AS rule,
          (a.units IS NOT NULL OR a.ranges IS NOT NULL) AS granted
        FROM (
          SELECT t.col, t.ut, t.ty,
            coalesce(t.grp, -row_number() OVER (ORDER BY t.col, t.ut)::integer) AS key
          FROM jsonb_to_recordset(p_mappings) AS t (col text, ut text, ty text, grp integer)
        ) m
        CROSS JOIN LATERAL (
          SELECT
            array_agg(DISTINCT p.unit_id) FILTER (WHERE p.unit_id IS NOT NULL) AS units,
            jsonb_agg(DISTINCT p.range) FILTER (WHERE p.range IS NOT NULL) AS ranges
          FROM access.policies p
          WHERE p.unit_type = m.ut AND p.subject = p_subject AND access.covers(p.scope, p_scope)
        ) a
      ) r
      GROUP BY r.key
      HAVING bool_and(r.granted)
    ) g;
  END IF;
RETURN v_policy;
END $$;
-- +goose StatementEnd
COMMENT ON FUNCTION access.policy(text, text, text, jsonb) IS 'Owner-only policy facts. NULL denies every row.';
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.access(p_table regclass)
RETURNS TABLE (
    source text,
    include jsonb,
    exclude jsonb,
    policy jsonb,
    backend text,
    reference text
)
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp AS $$
DECLARE
  c_all CONSTANT jsonb := '[{"type":"all"}]';
  v_schema text; v_table text; v_meta data_proxy.meta; v_policy jsonb;
  v_state jsonb; v_unpublished boolean; v_held jsonb := '[]'; v_part jsonb;
  v_backends text[]; v_config jsonb; v_source text; v_backend text;
  v_contains jsonb; v_seen jsonb := '[]'; v_reference text;
BEGIN
  IF NOT rbac.can('read_api') THEN
    RAISE EXCEPTION 'The token lacks the read_api permission' USING ERRCODE='insufficient_privilege';
  END IF;
  SELECT n.nspname,c.relname INTO v_schema,v_table
    FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE c.oid=p_table;
  IF rbac.reaches(v_schema) THEN
    SELECT * INTO v_meta FROM data_proxy.meta m WHERE m.schema_name=v_schema AND m.table_name=v_table;
  END IF;
  IF v_meta.table_name IS NULL THEN
    RAISE EXCEPTION 'The token has no access to this table' USING ERRCODE='insufficient_privilege';
  END IF;
  SELECT string_to_array(o.option_value,',') INTO v_backends FROM pg_foreign_table t,
    LATERAL pg_options_to_table(t.ftoptions) o WHERE t.ftrelid=p_table AND o.option_name='backends';
  IF v_backends IS NULL OR v_backends IS DISTINCT FROM (
    SELECT array_agg((e.value->>'backend')||CASE WHEN e.value ? 'source'
      THEN ':'||(e.value->>'source') ELSE '' END ORDER BY e.ordinality)
    FROM jsonb_array_elements(v_meta.backends) WITH ORDINALITY e
  ) THEN
    RAISE EXCEPTION 'The backend definitions differ from the table options. Republish the table'
      USING ERRCODE='invalid_parameter_value';
  END IF;
  v_policy:=access.policy(v_meta.schema_name,v_meta.scope_path,current_setting(v_meta.claim_setting,true),v_meta.rls_mappings);
  IF v_policy IS NULL THEN RETURN; END IF;
  SELECT s.state INTO v_state FROM data_proxy.state s WHERE s.table_name=v_meta.source_table;
  v_unpublished := NOT FOUND;
  IF v_unpublished THEN v_held := '[]';
  ELSIF jsonb_typeof(v_state->'partitions') IS DISTINCT FROM 'object' THEN v_held := c_all;
  ELSE
    FOR v_part IN SELECT p.value->'selection' FROM jsonb_each(v_state->'partitions') p ORDER BY p.key LOOP
      IF v_part->>'type'='remainder' THEN
        v_held := v_held || jsonb_build_array(jsonb_build_object('type','remainder','column',v_part->>'column',
          'start',v_part->>'start','end',v_part->>'end'));
      ELSIF v_part->>'type' IN ('range','time_range') THEN
        v_held := v_held || jsonb_build_array(jsonb_build_object('type','range','column',v_part->>'column',
          'lower',v_part->>'lower','upper',v_part->>'upper'));
      ELSE RAISE EXCEPTION 'Unknown partition selection' USING ERRCODE='invalid_parameter_value';
      END IF;
    END LOOP;
  END IF;
  FOR v_config IN SELECT value FROM jsonb_array_elements(v_meta.backends) LOOP
    v_backend := v_config->>'backend';
    v_source := coalesce(v_config->>'source',v_backend);
    v_reference := coalesce(v_config->>'reference',v_meta.source_table);
    v_contains := CASE WHEN v_config->>'coverage'='synced' THEN v_held ELSE c_all END;
    IF v_contains <> '[]' THEN
      RETURN QUERY SELECT v_source,v_contains,v_seen,v_policy,v_backend,v_reference;
      IF v_contains=c_all THEN RETURN; END IF;
      v_seen := v_seen || v_contains;
    END IF;
  END LOOP;
  IF v_seen='[]' AND v_unpublished THEN
    RAISE EXCEPTION 'table % has no published data',v_meta.source_table USING ERRCODE='PT404';
  END IF;
END $$;
-- +goose StatementEnd
-- +goose StatementBegin
CREATE FUNCTION data_proxy.rpc_schema(p_permission text DEFAULT NULL) RETURNS text
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp AS $$
DECLARE selected text;
BEGIN
  selected:=nullif(current_setting('request.headers',true),'')::jsonb->>'x-data-proxy-schema';
  IF selected IS NULL OR NOT rbac.reaches(selected)
    THEN
    RAISE EXCEPTION 'The token does not reach the requested schema' USING ERRCODE='PT403';
  END IF;
  IF p_permission IS NOT NULL AND NOT rbac.can(p_permission) THEN
    RAISE EXCEPTION 'The token lacks the requested permission' USING ERRCODE='insufficient_privilege';
  END IF;
  RETURN selected;
END $$;
-- +goose StatementEnd
COMMENT ON FUNCTION data_proxy.rpc_schema(text) IS 'Validate routed schema context and the caller operation permission.';
-- +goose ENVSUB ON
REVOKE ALL ON FUNCTION access.policy(text, text, text, jsonb),
data_proxy.rpc_schema(text) FROM public,
"${AUTH_USER_ROLE}";
-- +goose ENVSUB OFF

-- +goose Down
DROP FUNCTION data_proxy.rpc_schema(text);
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.access(p_table regclass)
RETURNS TABLE (
    source text,
    include jsonb,
    exclude jsonb,
    policy jsonb,
    backend text,
    reference text
)
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp AS $$
DECLARE
  c_all CONSTANT jsonb := '[{"type":"all"}]';
  v_schema text; v_table text; v_meta data_proxy.meta; v_policy jsonb;
  v_state jsonb; v_unpublished boolean; v_held jsonb := '[]'; v_part jsonb;
  v_backends text[]; v_config jsonb; v_source text; v_backend text;
  v_contains jsonb; v_seen jsonb := '[]'; v_reference text;
BEGIN
  IF NOT rbac.can('read_api') THEN
    RAISE EXCEPTION 'The token lacks the read_api permission' USING ERRCODE='insufficient_privilege';
  END IF;
  SELECT n.nspname,c.relname INTO v_schema,v_table
    FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE c.oid=p_table;
  IF rbac.reaches(v_schema) THEN
    SELECT * INTO v_meta FROM data_proxy.meta m WHERE m.schema_name=v_schema AND m.table_name=v_table;
  END IF;
  IF v_meta.table_name IS NULL THEN
    RAISE EXCEPTION 'The token has no access to this table' USING ERRCODE='insufficient_privilege';
  END IF;
  SELECT string_to_array(o.option_value,',') INTO v_backends FROM pg_foreign_table t,
    LATERAL pg_options_to_table(t.ftoptions) o WHERE t.ftrelid=p_table AND o.option_name='backends';
  IF v_backends IS NULL OR v_backends IS DISTINCT FROM (
    SELECT array_agg((e.value->>'backend')||CASE WHEN e.value ? 'source'
      THEN ':'||(e.value->>'source') ELSE '' END ORDER BY e.ordinality)
    FROM jsonb_array_elements(v_meta.backends) WITH ORDINALITY e
  ) THEN
    RAISE EXCEPTION 'The backend definitions differ from the table options. Republish the table'
      USING ERRCODE='invalid_parameter_value';
  END IF;
  IF rbac.whole(v_meta.schema_name) OR EXISTS (
    SELECT FROM access.policies p
    WHERE p.subject = current_setting(v_meta.claim_setting,true) AND access.covers(p.scope, v_meta.scope_path)
      AND p.unit_type = '*' AND p.unit_id = '*'
  ) THEN
    v_policy := '{"all": true}';
  ELSE
    SELECT CASE WHEN count(*) > 0 THEN jsonb_build_object('any_of', jsonb_agg(g.rules ORDER BY g.key)) END
    INTO v_policy
    FROM (
      SELECT r.key, jsonb_build_object('all_of', jsonb_agg(r.rule ORDER BY r.col, r.ut)) AS rules
      FROM (
        SELECT
          m.key, m.col, m.ut,
          jsonb_build_object('column', m.col, 'type', m.ty)
            || CASE WHEN a.units IS NOT NULL THEN jsonb_build_object('values', a.units) ELSE '{}' END
            || CASE WHEN a.ranges IS NOT NULL THEN jsonb_build_object('ranges', a.ranges) ELSE '{}' END AS rule,
          (a.units IS NOT NULL OR a.ranges IS NOT NULL) AS granted
        FROM (
          SELECT t.col, t.ut, t.ty,
            coalesce(t.grp, -row_number() OVER (ORDER BY t.col, t.ut)::integer) AS key
          FROM jsonb_to_recordset(v_meta.rls_mappings) AS t (col text, ut text, ty text, grp integer)
        ) m
        CROSS JOIN LATERAL (
          SELECT
            array_agg(DISTINCT p.unit_id) FILTER (WHERE p.unit_id IS NOT NULL) AS units,
            jsonb_agg(DISTINCT p.range) FILTER (WHERE p.range IS NOT NULL) AS ranges
          FROM access.policies p
          WHERE p.unit_type = m.ut AND p.subject = current_setting(v_meta.claim_setting,true) AND access.covers(p.scope, v_meta.scope_path)
        ) a
      ) r
      GROUP BY r.key
      HAVING bool_and(r.granted)
    ) g;
  END IF;
  IF v_policy IS NULL THEN RETURN; END IF;
  SELECT s.state INTO v_state FROM data_proxy.state s WHERE s.table_name=v_meta.source_table;
  v_unpublished := NOT FOUND;
  IF v_unpublished THEN v_held := '[]';
  ELSIF jsonb_typeof(v_state->'partitions') IS DISTINCT FROM 'object' THEN v_held := c_all;
  ELSE
    FOR v_part IN SELECT p.value->'selection' FROM jsonb_each(v_state->'partitions') p ORDER BY p.key LOOP
      IF v_part->>'type'='remainder' THEN
        v_held := v_held || jsonb_build_array(jsonb_build_object('type','remainder','column',v_part->>'column',
          'start',v_part->>'start','end',v_part->>'end'));
      ELSIF v_part->>'type' IN ('range','time_range') THEN
        v_held := v_held || jsonb_build_array(jsonb_build_object('type','range','column',v_part->>'column',
          'lower',v_part->>'lower','upper',v_part->>'upper'));
      ELSE RAISE EXCEPTION 'Unknown partition selection' USING ERRCODE='invalid_parameter_value';
      END IF;
    END LOOP;
  END IF;
  FOR v_config IN SELECT value FROM jsonb_array_elements(v_meta.backends) LOOP
    v_backend := v_config->>'backend';
    v_source := coalesce(v_config->>'source',v_backend);
    v_reference := coalesce(v_config->>'reference',v_meta.source_table);
    v_contains := CASE WHEN v_config->>'coverage'='synced' THEN v_held ELSE c_all END;
    IF v_contains <> '[]' THEN
      RETURN QUERY SELECT v_source,v_contains,v_seen,v_policy,v_backend,v_reference;
      IF v_contains=c_all THEN RETURN; END IF;
      v_seen := v_seen || v_contains;
    END IF;
  END LOOP;
  IF v_seen='[]' AND v_unpublished THEN
    RAISE EXCEPTION 'table % has no published data',v_meta.source_table USING ERRCODE='PT404';
  END IF;
END $$;
-- +goose StatementEnd
DROP FUNCTION access.policy(text, text, text, jsonb);
