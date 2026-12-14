-- +goose Up
-- squawk-ignore-file ban-drop-function
-- Section 5 of refactor.txt: data_proxy.access(regclass) answers what a caller may read from one table and where the
-- rows are. It checks the token, returns the row policy as data and never as SQL text, returns the sources with
-- disjoint slices, and returns the pinned snapshot. The core calls it as the extension owner at execution time.
-- No request role runs it, because it shows the policy of any subject that the claims name.
-- It is not SECURITY DEFINER. The owner reads access.policy without row security, and the claims come from settings.
-- The routing functions plan_sources, covered_by_dl and rls_where stay until the C composer calls this one.
-- With one DuckLake source and one fallback the slices are: DuckLake holds its selections, and the first fallback holds
-- the rest. A later fallback holds nothing, because the first one holds every row that DuckLake lacks.

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.access(p_table regclass)
 RETURNS TABLE (
     source text, include jsonb, exclude jsonb, policy jsonb, snapshot bigint
 )
 LANGUAGE plpgsql
 STABLE
 SET search_path = pg_catalog, pg_temp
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
    SELECT FROM access.policy p
    WHERE p.subject = v_subject AND data_proxy.covers(p.scope, v_meta.scope_path)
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
          FROM access.policy p
          WHERE p.unit_type = m.ut AND p.subject = v_subject AND data_proxy.covers(p.scope, v_meta.scope_path)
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
$$Say what the caller may read from one table, and where the rows are
Checks read_api and the schema of the token. Returns one row for each source that runs: the selections that it holds, the selections to leave out, the row policy as data, and the snapshot. Returns no row when the policy gives the caller no row. Only the extension owner runs it.$$;

-- +goose Down
DROP FUNCTION data_proxy.access(regclass);
