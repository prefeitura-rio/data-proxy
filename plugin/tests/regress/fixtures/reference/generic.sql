{# Install the table check, the row policy and the change feed of the routing schema. #}
-- noqa: disable=LT05
{#
The wrappers are SECURITY DEFINER functions of the data schemas, and the request role cannot call these functions itself.
Every function checks the permission and the schemas claim of the token, and it never builds SQL from a name that
meta does not list. A refused table and an unknown table give the same error.
#}

-- The facts of one table, after the checks of the token: the permission, the schemas claim and the table.
CREATE OR REPLACE FUNCTION {{ schema }}.require_table(
  p_schema text, p_table text, p_permission text
) RETURNS {{ schema }}.meta
LANGUAGE plpgsql STABLE AS $$
DECLARE
  v_meta {{ schema }}.meta;
BEGIN
  IF NOT rbac.can(p_permission) THEN
    RAISE EXCEPTION 'The token lacks the % permission', p_permission
      USING ERRCODE = 'insufficient_privilege';
  END IF;

  IF rbac.reaches(p_schema) THEN
    SELECT * INTO v_meta FROM {{ schema }}.meta m
    WHERE m.schema_name = p_schema AND m.table_name = p_table;
  END IF;

  IF v_meta.table_name IS NULL THEN
    RAISE EXCEPTION 'The token has no access to this table'
      USING ERRCODE = 'insufficient_privilege';
  END IF;
  RETURN v_meta;
END;
$$;

-- The row policy of a table as a DuckDB WHERE clause: empty for every row, NULL for no row.
-- A token with schema:* for the schema, or with *, or a subject with the grant (*, *) in a scope that covers
-- the table, reads every row. Every other request reads the rows of its unit grants, so a table with no
-- rules, which has no unit mapping, returns no row.
-- The order of the units in a list is not part of the policy: IN ('a','b') and IN ('b','a') match the same rows,
-- so the list has no ORDER BY, which cost 5 ms for a subject with 2,000 grants.
CREATE OR REPLACE FUNCTION {{ schema }}.rls_where(
  p_schema text,
  p_scope text,
  p_subject text,
  p_mappings jsonb,
  p_list_form boolean
) RETURNS text
LANGUAGE plpgsql STABLE AS $$
DECLARE
  v_where text;
BEGIN
  IF rbac.whole(p_schema) OR EXISTS (
    SELECT 1 FROM access.policies p
    WHERE p.subject = p_subject AND access.covers(p.scope, p_scope)
      AND p.attribute = '*' AND p.value = '*'
  ) THEN
    RETURN '';
  END IF;

  SELECT string_agg(term, ' OR ') INTO v_where
  FROM (
    SELECT
      CASE WHEN count(*) = 1 THEN min(rule_filter)
        ELSE '(' || string_agg(rule_filter, ' AND ' ORDER BY col, attr) || ')'
      END AS term
    FROM (
      SELECT
        col, attr, key,
        CASE WHEN unit_filter IS NULL THEN interval_filter
            WHEN interval_filter IS NULL THEN unit_filter
            ELSE '(' || unit_filter || ' OR ' || interval_filter || ')' END AS rule_filter
      FROM (SELECT
        t.col,
        t.attr,
        coalesce(t.grp, -row_number() OVER (ORDER BY t.col, t.attr)) AS key,
        CASE
          WHEN count(p.value) = 0 THEN NULL
          WHEN t.ty = 'VARCHAR[]' THEN
            format('list_has_any(%I, [%s])', t.col, string_agg(quote_literal(p.value), ','))
          ELSE format(
            CASE WHEN p_list_form
              THEN 'CAST(%I AS VARCHAR) IN (SELECT unnest([%s]))'
              ELSE '%I IN (%s)'
            END,
            t.col,
            string_agg(quote_literal(p.value), ',')
          )
        END AS unit_filter,
        '(' || string_agg(DISTINCT {{ schema }}.interval_predicate(p.interval, t.ty, t.col), ' OR ') || ')' AS interval_filter
      FROM jsonb_to_recordset(p_mappings) AS t(col text, attr text, ty text, grp integer)
      LEFT JOIN access.policies p
        ON p.attribute = t.attr AND p.subject = p_subject
        AND access.covers(p.scope, p_scope)
      GROUP BY t.grp, t.col, t.ty, t.attr) AS comparisons
    ) AS rules
    GROUP BY key
    HAVING bool_and(rule_filter IS NOT NULL)
  ) AS terms;

  IF v_where IS NULL THEN
    RETURN NULL;
  END IF;
  RETURN 'WHERE (' || v_where || ')';
END;
$$;

-- Attach the read-only DuckLake catalog of one schema under the alias dl_<schema>, after the allocator
-- of DuckDB is set to purge freed memory in the background.
CREATE OR REPLACE FUNCTION {{ schema }}.attach_ducklake(
  p_schema text, p_data_path text
) RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
  PERFORM duckdb.raw_query(
    'LOAD httpfs; LOAD postgres_scanner; LOAD ducklake; '
    || 'SET allocator_background_threads = true; SET allocator_flush_threshold = ''16MiB'''
  );
  PERFORM duckdb.raw_query(format(
    'ATTACH IF NOT EXISTS %L AS %I (DATA_PATH %L, METADATA_SCHEMA %L, READ_ONLY)',
    'ducklake:ducklake_catalog', 'dl_' || p_schema, p_data_path, p_schema
  ));
END;
$$;

-- The changed rows of a table between two snapshots. Each row holds the change and, in data, the columns of the table.
CREATE OR REPLACE FUNCTION {{ schema }}.changes(
  p_schema text,
  p_table text,
  p_start bigint,
  p_end bigint
) RETURNS TABLE (
  change_snapshot_id bigint,
  change_row_id bigint,
  change_type text,
  data jsonb
)
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog, {{ schema }}, pg_temp AS $$
DECLARE
  v_meta {{ schema }}.meta;
  v_where text;
  v_end bigint;
  v_view text;
  v_row record;
BEGIN
  v_meta := {{ schema }}.require_table(p_schema, p_table, 'read_ducklake');
  v_where := {{ schema }}.rls_where(
    p_schema, v_meta.scope_path, current_setting(v_meta.claim_setting, true), v_meta.rls_mappings, true
  );
  IF v_where IS NULL THEN
    RETURN;
  END IF;

  PERFORM {{ schema }}.attach_ducklake(p_schema, v_meta.data_path);

  IF p_end IS NULL THEN
    EXECUTE format('SELECT %I.snapshot()', p_schema) INTO v_end;
  ELSE
    v_end := p_end;
  END IF;

  IF p_start IS NULL OR p_start < 0 OR v_end < p_start THEN
    RAISE EXCEPTION 'Invalid snapshot range' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  PERFORM {{ schema }}.assert_snapshot_exists(p_start, p_schema);
  PERFORM {{ schema }}.assert_snapshot_exists(v_end, p_schema);

  v_view := 'dl_changes_' || p_schema || '_' || p_table;
  PERFORM duckdb.raw_query(format(
    'CREATE OR REPLACE VIEW %I AS SELECT snapshot_id AS change_snapshot_id, rowid AS change_row_id, change_type, '
    || 'struct_pack(%s) AS change_data FROM %I.table_changes(%L, %s, %s) %s',
    v_view,
    (
      SELECT string_agg({{ schema }}.quote_column(c) || ' := ' || {{ schema }}.quote_column(c), ', ' ORDER BY n)
      FROM unnest(v_meta.column_names) WITH ORDINALITY AS names(c, n)
    ),
    'dl_' || p_schema,
    p_table,
    p_start,
    v_end,
    v_where
  ));

  FOR v_row IN EXECUTE format(
    'SELECT r[''change_snapshot_id'']::bigint AS snapshot_id, r[''change_row_id'']::bigint AS row_id, '
    || 'r[''change_type'']::text AS kind, r[''change_data'']::text AS body '
    || 'FROM duckdb.query(%L) r',
    format(
      'SELECT change_snapshot_id, change_row_id, change_type, CAST(to_json(change_data) AS VARCHAR) AS change_data FROM %I',
      v_view
    )
  )
  LOOP
    change_snapshot_id := v_row.snapshot_id;
    change_row_id := v_row.row_id;
    change_type := v_row.kind;
    data := v_row.body::jsonb;
    RETURN NEXT;
  END LOOP;
END;
$$;

REVOKE ALL ON FUNCTION
  {{ schema }}.require_table(text, text, text),
  {{ schema }}.rls_where(text, text, text, jsonb, boolean),
  {{ schema }}.attach_ducklake(text, text),
  {{ schema }}.changes(text, text, bigint, bigint)
FROM public
