-- +goose Up
-- squawk-ignore-file ban-drop-function,ban-drop-column,prefer-robust-stmts
-- Goose runs this hard cut atomically. Only serving metadata loses obsolete columns, never source rows.
-- The result adds backend identity. No stored SQL object depends on this owner-only execution interface.
-- +goose StatementBegin
CREATE FUNCTION data_proxy.valid_backends(document jsonb) RETURNS boolean
LANGUAGE plpgsql IMMUTABLE STRICT
SET search_path = pg_catalog, pg_temp
AS $function$
DECLARE
  item jsonb;
BEGIN
  IF jsonb_typeof(document) <> 'array' THEN RETURN FALSE; END IF;
  IF jsonb_array_length(document) = 0 THEN RETURN FALSE; END IF;
  FOR item IN SELECT value FROM jsonb_array_elements(document) LOOP
    IF jsonb_typeof(item) IS DISTINCT FROM 'object' THEN RETURN FALSE; END IF;
    IF EXISTS (SELECT FROM jsonb_object_keys(item) k WHERE k NOT IN ('backend', 'source', 'reference'))
      OR jsonb_typeof(item -> 'backend') IS DISTINCT FROM 'string'
      OR NOT coalesce(item ->> 'backend' ~ '^[a-z][a-z0-9_]*$', FALSE) THEN
      RETURN FALSE;
    END IF;
    IF item ->> 'backend' = 'duckdb' THEN
      IF jsonb_typeof(item -> 'source') IS DISTINCT FROM 'string'
        OR NOT coalesce(item ->> 'source' ~ '^[a-z][a-z0-9_]*$', FALSE) THEN RETURN FALSE; END IF;
    ELSIF item ->> 'source' IS NOT NULL THEN
      RETURN FALSE;
    END IF;
    IF item ->> 'reference' IS NOT NULL AND
      (jsonb_typeof(item -> 'reference') <> 'string' OR item ->> 'reference' = '') THEN
      RETURN FALSE;
    END IF;
  END LOOP;
  RETURN TRUE;
END;
$function$;
-- +goose StatementEnd
COMMENT ON FUNCTION data_proxy.valid_backends(jsonb) IS
'Validate the closed, ordered read backend list independently of ingestion source settings and registry availability.';
REVOKE ALL ON FUNCTION data_proxy.valid_backends(jsonb) FROM public;
-- +goose ENVSUB ON
GRANT EXECUTE ON FUNCTION data_proxy.valid_backends(jsonb) TO "${AUTH_USER_ROLE}";
-- +goose ENVSUB OFF

ALTER TABLE data_proxy.meta
ADD COLUMN backends jsonb NOT NULL DEFAULT '[{"backend":"duckdb","source":"ducklake"}]'
  CHECK (data_proxy.valid_backends(backends)),
DROP COLUMN view,
DROP COLUMN max_rows,
DROP COLUMN fallbacks;
COMMENT ON COLUMN data_proxy.meta.backends IS
'Ordered read backend definitions, including owner-published source references. Ingestion source configuration is separate.';

DROP FUNCTION data_proxy.access(regclass);

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.access(p_table regclass)
 RETURNS TABLE (
     source text, include jsonb, exclude jsonb, policy jsonb,
     snapshot bigint, backend text, reference text
 )
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
DECLARE
  c_all CONSTANT jsonb := '[{"type": "all"}]';
  v_schema text;
  v_table text;
  v_meta data_proxy.meta;
  v_subject text;
  v_policy jsonb;
  v_pinned bigint;
  v_state jsonb;
  v_unpublished boolean;
  v_held jsonb := '[]';
  v_part jsonb;
  v_backends text[];
  v_entry text;
  v_config jsonb;
  v_reference text;
  v_position integer := 0;
  v_backend text;
  v_source text;
  v_contains jsonb;
  v_seen jsonb := '[]';
BEGIN
  IF NOT rbac.can('read_api') THEN
    RAISE EXCEPTION 'The token lacks the read_api permission' USING ERRCODE = 'insufficient_privilege';
  END IF;

  SELECT n.nspname, c.relname INTO v_schema, v_table
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.oid = p_table;

  IF rbac.reaches(v_schema) THEN
    SELECT * INTO v_meta FROM data_proxy.meta m WHERE m.schema_name = v_schema AND m.table_name = v_table;
  END IF;
  IF v_meta.table_name IS NULL THEN
    RAISE EXCEPTION 'The token has no access to this table' USING ERRCODE = 'insufficient_privilege';
  END IF;

  SELECT string_to_array(o.option_value, ',') INTO v_backends
  FROM pg_foreign_table t CROSS JOIN LATERAL pg_options_to_table(t.ftoptions) o
  WHERE t.ftrelid = p_table AND o.option_name = 'backends';

  v_backends := array_replace(v_backends, 'duckdb', 'duckdb:ducklake');
  IF v_backends IS DISTINCT FROM (
    SELECT array_agg(CASE WHEN e.value ->> 'backend' = 'duckdb'
      THEN 'duckdb:' || (e.value ->> 'source') ELSE e.value ->> 'backend' END ORDER BY e.ordinality)
    FROM jsonb_array_elements(v_meta.backends) WITH ORDINALITY e
  ) THEN
    RAISE EXCEPTION 'The backend definitions differ from the table options. Republish the table'
      USING ERRCODE = 'invalid_parameter_value';
  END IF;
  IF v_backends IS NULL THEN
    RAISE EXCEPTION 'The table requires a backends option' USING ERRCODE = 'invalid_parameter_value';
  END IF;

  v_pinned := data_proxy.requested_snapshot();
  v_subject := current_setting(v_meta.claim_setting, true);

  -- The row policy. {"all": true} reads every row. NULL reads none, so no backend runs.
  -- A group is a list of rules that all hold. The policy is a list of groups, and one group is enough.
  IF rbac.whole(v_meta.schema_name) OR EXISTS (
    SELECT FROM access.policies p
    WHERE p.subject = v_subject AND access.covers(p.scope, v_meta.scope_path)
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
          WHERE p.unit_type = m.ut AND p.subject = v_subject AND access.covers(p.scope, v_meta.scope_path)
        ) a
      ) r
      GROUP BY r.key
      HAVING bool_and(r.granted)
    ) g;
  END IF;
  IF v_policy IS NULL THEN
    RETURN;
  END IF;

  -- A pinned snapshot reads DuckLake whole, with no fallback and no slice.
  IF v_pinned IS NOT NULL THEN
    IF NOT (v_backends && ARRAY['duckdb', 'duckdb:ducklake']) THEN
      RAISE EXCEPTION 'A pinned snapshot requires the DuckLake backend' USING ERRCODE = 'feature_not_supported';
    END IF;
    RETURN QUERY SELECT 'ducklake'::text, c_all, '[]'::jsonb, v_policy, v_pinned, 'duckdb'::text,
      coalesce((SELECT e ->> 'reference' FROM jsonb_array_elements(v_meta.backends) e
        WHERE e ->> 'backend' = 'duckdb' AND e ->> 'source' = 'ducklake' LIMIT 1),
        split_part(v_meta.source_table, '.', -1));
    RETURN;
  END IF;

  -- What DuckLake holds: nothing, every row, or the selections of the published partitions.
  SELECT s.state INTO v_state FROM data_proxy.state s WHERE s.table_name = v_meta.source_table;
  v_unpublished := NOT FOUND;
  IF v_unpublished THEN
    v_held := '[]';
  ELSIF jsonb_typeof(v_state -> 'partitions') IS DISTINCT FROM 'object' THEN
    v_held := c_all;
  ELSE
    FOR v_part IN SELECT p.value -> 'selection' FROM jsonb_each(v_state -> 'partitions') p ORDER BY p.key LOOP
      IF v_part ->> 'type' = 'remainder' THEN
        v_held := v_held || jsonb_build_array(jsonb_build_object(
          'type', 'remainder', 'column', v_part ->> 'column', 'start', v_part ->> 'start', 'end', v_part ->> 'end'));
      ELSIF v_part ->> 'type' IN ('range', 'time_range') THEN
        v_held := v_held || jsonb_build_array(jsonb_build_object(
          'type', 'range', 'column', v_part ->> 'column', 'lower', v_part ->> 'lower', 'upper', v_part ->> 'upper'));
      ELSE
        RAISE EXCEPTION 'Unknown partition selection %', v_part ->> 'type' USING ERRCODE = 'invalid_parameter_value';
      END IF;
    END LOOP;
  END IF;

  -- The ordered backend list is the sole routing contract.
  FOREACH v_entry IN ARRAY v_backends LOOP
    v_config := v_meta.backends -> v_position;
    v_position := v_position + 1;
    v_backend := split_part(v_entry, ':', 1);
    v_source := CASE
      WHEN v_backend = 'duckdb' THEN coalesce(nullif(split_part(v_entry, ':', 2), ''), 'ducklake')
      ELSE v_backend
    END;
    v_reference := coalesce(v_config ->> 'reference', CASE
      WHEN v_backend = 'duckdb' AND v_source = 'ducklake' THEN split_part(v_meta.source_table, '.', -1)
      ELSE v_meta.source_table END);
    v_contains := CASE WHEN v_backend = 'duckdb' AND v_source = 'ducklake' THEN v_held ELSE c_all END;
    IF v_contains <> '[]' THEN
      RETURN QUERY SELECT v_source, v_contains, v_seen, v_policy, NULL::bigint, v_backend, v_reference;
      IF v_contains = c_all THEN
        RETURN;
      END IF;
      v_seen := v_seen || v_contains;
    END IF;
  END LOOP;
  IF v_seen = '[]' AND v_unpublished THEN
    RAISE EXCEPTION 'table % has no published data', v_meta.source_table USING ERRCODE = 'PT404';
  END IF;
END;
$function$;
-- +goose StatementEnd

REVOKE ALL ON FUNCTION data_proxy.access(regclass) FROM public;
COMMENT ON FUNCTION data_proxy.access(regclass) IS
'Check the token and return the execution-time policy, backend, source, disjoint selections and pinned snapshot. Only the extension owner calls this function.';

-- +goose StatementBegin
CREATE FUNCTION data_proxy.publish(p_schema text, p_table text, definition jsonb)
RETURNS void
LANGUAGE plpgsql
SET search_path = pg_catalog, pg_temp
AS $function$
DECLARE
  item jsonb;
  declarations text[] := '{}';
  entries text[] := '{}';
  names text[] := '{}';
  column_type regtype;
  relation_kind "char";
  wrapper_name text;
  key_option text := '';
BEGIN
  IF jsonb_typeof(definition -> 'columns') IS DISTINCT FROM 'array'
    OR jsonb_array_length(definition -> 'columns') = 0
    OR jsonb_typeof(definition -> 'backends') IS DISTINCT FROM 'array'
    OR jsonb_array_length(definition -> 'backends') = 0 THEN
    RAISE EXCEPTION 'Publication requires columns and backends' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  FOR item IN SELECT value FROM jsonb_array_elements(definition -> 'columns') LOOP
    column_type := to_regtype(item ->> 'type');
    IF column_type IS NULL OR nullif(item ->> 'name', '') IS NULL
      OR nullif(item ->> 'source_type', '') IS NULL THEN
      RAISE EXCEPTION 'Invalid publication column' USING ERRCODE = 'invalid_parameter_value';
    END IF;
    declarations := array_append(declarations, format('%I %s OPTIONS (source_type %L)',
      item ->> 'name', format_type(column_type, NULL), item ->> 'source_type'));
    names := array_append(names, item ->> 'name');
  END LOOP;
  IF NOT data_proxy.valid_backends(definition -> 'backends') THEN
    RAISE EXCEPTION 'Invalid publication backend' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  FOR item IN SELECT value FROM jsonb_array_elements(definition -> 'backends') LOOP
    entries := array_append(entries, (item ->> 'backend') || CASE WHEN item ->> 'backend' = 'duckdb'
      THEN ':' || (item ->> 'source') ELSE '' END);
  END LOOP;
  IF definition ->> 'unique_key' IS NOT NULL THEN
    IF NOT ((definition ->> 'unique_key') = ANY(names)) THEN
      RAISE EXCEPTION 'Publication unique_key must name a column' USING ERRCODE = 'invalid_parameter_value';
    END IF;
    key_option := format(', unique_key %L', definition ->> 'unique_key');
  END IF;
  SELECT c.relkind, w.fdwname INTO relation_kind, wrapper_name
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace
  LEFT JOIN pg_foreign_table t ON t.ftrelid = c.oid
  LEFT JOIN pg_foreign_server s ON s.oid = t.ftserver
  LEFT JOIN pg_foreign_data_wrapper w ON w.oid = s.srvfdw
  WHERE n.nspname = p_schema AND c.relname = p_table;
  IF relation_kind IS NOT NULL AND (relation_kind <> 'f' OR wrapper_name IS DISTINCT FROM 'pg_data_proxy') THEN
    RAISE EXCEPTION 'Publication cannot replace an unmanaged relation' USING ERRCODE = 'wrong_object_type';
  END IF;

  CREATE SERVER IF NOT EXISTS data_proxy FOREIGN DATA WRAPPER pg_data_proxy;
  EXECUTE format('DROP FOREIGN TABLE IF EXISTS %I.%I', p_schema, p_table);
  EXECUTE format('CREATE FOREIGN TABLE %I.%I (%s) SERVER data_proxy OPTIONS (backends %L%s, rows ''1000'')',
    p_schema, p_table, array_to_string(declarations, ', '), array_to_string(entries, ','), key_option);
  INSERT INTO data_proxy.meta (schema_name, table_name, source_table, scope_path, claim_setting,
    data_path, column_names, rls_mappings, backends)
  VALUES (p_schema, p_table, definition ->> 'source', definition ->> 'scope', definition ->> 'claim',
    definition ->> 'data_path', names, definition -> 'rls', definition -> 'backends')
  ON CONFLICT (schema_name, table_name) DO UPDATE SET source_table = excluded.source_table,
    scope_path = excluded.scope_path, claim_setting = excluded.claim_setting, data_path = excluded.data_path,
    column_names = excluded.column_names, rls_mappings = excluded.rls_mappings, backends = excluded.backends;
  IF definition ->> 'signature' IS NOT NULL THEN
    EXECUTE format('COMMENT ON FOREIGN TABLE %I.%I IS %L', p_schema, p_table, definition ->> 'signature');
  END IF;
-- +goose ENVSUB ON
  EXECUTE format('GRANT SELECT ON %I.%I TO %I', p_schema, p_table, '${AUTH_USER_ROLE}');
-- +goose ENVSUB OFF
END;
$function$;
-- +goose StatementEnd
REVOKE ALL ON FUNCTION data_proxy.publish(text, text, jsonb) FROM public;
COMMENT ON FUNCTION data_proxy.publish(text, text, jsonb) IS
'Publish an owner-controlled backend foreign table, metadata and request-role grant atomically. Reject native tables and invalid declarations.';

-- +goose Down
DROP FUNCTION data_proxy.publish(text, text, jsonb);
DROP FUNCTION data_proxy.access(regclass);
ALTER TABLE data_proxy.meta
ADD COLUMN view text NOT NULL DEFAULT '',
ADD COLUMN max_rows bigint NOT NULL DEFAULT 1000,
ADD COLUMN fallbacks jsonb NOT NULL DEFAULT '[]';
UPDATE data_proxy.meta SET view = 'dl_' || schema_name || '_' || table_name,
  fallbacks
  = (SELECT coalesce(jsonb_agg(jsonb_build_object('name', e ->> 'source')), '[]')
    FROM jsonb_array_elements(backends) AS e
WHERE e ->> 'source' <> 'ducklake');
ALTER TABLE data_proxy.meta DROP COLUMN backends;
DROP FUNCTION data_proxy.valid_backends(jsonb);

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.access(p_table regclass)
 RETURNS TABLE (
     source text, include jsonb, exclude jsonb, policy jsonb, snapshot bigint
 )
 LANGUAGE plpgsql
 STABLE
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
DECLARE
  c_all CONSTANT jsonb := '[{"type": "all"}]';
  v_schema text;
  v_table text;
  v_meta data_proxy.meta;
  v_subject text;
  v_policy jsonb;
  v_pinned bigint;
  v_state jsonb;
  v_unpublished boolean;
  v_held jsonb := '[]';
  v_part jsonb;
BEGIN
  IF NOT rbac.can('read_api') THEN
    RAISE EXCEPTION 'The token lacks the read_api permission' USING ERRCODE = 'insufficient_privilege';
  END IF;

  SELECT n.nspname, c.relname INTO v_schema, v_table
  FROM pg_class c JOIN pg_namespace n ON n.oid = c.relnamespace WHERE c.oid = p_table;

  IF rbac.mine(v_schema) THEN
    SELECT * INTO v_meta FROM data_proxy.meta m WHERE m.schema_name = v_schema AND m.table_name = v_table;
  END IF;
  IF v_meta.table_name IS NULL THEN
    RAISE EXCEPTION 'The token has no access to this table' USING ERRCODE = 'insufficient_privilege';
  END IF;

  v_pinned := data_proxy.requested_snapshot();
  v_subject := current_setting(v_meta.claim_setting, true);

  -- The row policy. {"all": true} reads every row. NULL reads none, so no backend runs.
  -- A group is a list of rules that all hold. The policy is a list of groups, and one group is enough.
  IF rbac.whole(v_meta.schema_name) OR EXISTS (
    SELECT FROM access.policies p
    WHERE p.subject = v_subject AND access.covers(p.scope, v_meta.scope_path)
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
          WHERE p.unit_type = m.ut AND p.subject = v_subject AND access.covers(p.scope, v_meta.scope_path)
        ) a
      ) r
      GROUP BY r.key
      HAVING bool_and(r.granted)
    ) g;
  END IF;
  IF v_policy IS NULL THEN
    RETURN;
  END IF;

  -- A pinned snapshot reads DuckLake whole, with no fallback and no slice.
  IF v_pinned IS NOT NULL THEN
    RETURN QUERY SELECT 'ducklake'::text, c_all, '[]'::jsonb, v_policy, v_pinned;
    RETURN;
  END IF;

  -- What DuckLake holds: nothing, every row, or the selections of the published partitions.
  SELECT s.state INTO v_state FROM data_proxy.state s WHERE s.table_name = v_meta.source_table;
  v_unpublished := NOT FOUND;
  IF v_unpublished THEN
    v_held := '[]';
  ELSIF jsonb_typeof(v_state -> 'partitions') IS DISTINCT FROM 'object' THEN
    v_held := c_all;
  ELSE
    FOR v_part IN SELECT p.value -> 'selection' FROM jsonb_each(v_state -> 'partitions') p ORDER BY p.key LOOP
      IF v_part ->> 'type' = 'remainder' THEN
        v_held := v_held || jsonb_build_array(jsonb_build_object(
          'type', 'remainder', 'column', v_part ->> 'column', 'start', v_part ->> 'start', 'end', v_part ->> 'end'));
      ELSIF v_part ->> 'type' IN ('range', 'time_range') THEN
        v_held := v_held || jsonb_build_array(jsonb_build_object(
          'type', 'range', 'column', v_part ->> 'column', 'lower', v_part ->> 'lower', 'upper', v_part ->> 'upper'));
      ELSE
        RAISE EXCEPTION 'Unknown partition selection %', v_part ->> 'type' USING ERRCODE = 'invalid_parameter_value';
      END IF;
    END LOOP;
  END IF;

  IF v_held <> '[]' THEN
    RETURN QUERY SELECT 'ducklake'::text, v_held, '[]'::jsonb, v_policy, NULL::bigint;
  END IF;
  IF v_held = c_all THEN
    RETURN;
  END IF;

  IF jsonb_array_length(v_meta.fallbacks) > 0 THEN
    RETURN QUERY SELECT v_meta.fallbacks -> 0 ->> 'name', c_all, v_held, v_policy, NULL::bigint;
  ELSIF v_unpublished THEN
    RAISE EXCEPTION 'table % has no published data', v_meta.source_table USING ERRCODE = 'PT404';
  END IF;
END;
$function$;
-- +goose StatementEnd

REVOKE ALL ON FUNCTION data_proxy.access(regclass) FROM public;
COMMENT ON FUNCTION data_proxy.access(regclass) IS
'Check the token and return the execution-time policy, backend, source, disjoint selections and pinned snapshot. Only the extension owner calls this function.';
