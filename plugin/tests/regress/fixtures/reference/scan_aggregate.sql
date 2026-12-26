{# Validate exact aggregate requests and finalize numeric averages without row caps. #}
-- Validate every aggregate input before any source query.
CREATE OR REPLACE FUNCTION {{ schema }}.scan_aggregate(p_request jsonb, p_columns jsonb)
RETURNS TABLE (
    select_list text,
    group_by text,
    carrier_list text,
    predicate text,
    empty_result text[]
)
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, {{ schema }}, pg_temp AS $$
DECLARE
  v_node jsonb;
  v_column text;
  v_type text;
  v_function text;
  v_expression text;
  v_alias text;
  v_select text[] := ARRAY[]::text[];
  v_carriers text[] := ARRAY[]::text[];
  v_counts text[] := ARRAY[]::text[];
  v_groups int := 0;
  v_index int := 0;
  v_scan jsonb;
BEGIN
  PERFORM {{ schema }}.require_request_version(p_request);
  IF jsonb_typeof(p_request) IS DISTINCT FROM 'object'
    OR p_request -> 'operation' IS DISTINCT FROM '"aggregate"'::jsonb
    OR p_request - ARRAY['operation','version','predicates','group_by','aggregates'] <> '{}'::jsonb THEN
    RAISE EXCEPTION 'Invalid aggregate request' USING ERRCODE='invalid_parameter_value';
  END IF;
  IF jsonb_typeof(p_request -> 'group_by') IS DISTINCT FROM 'array'
    OR jsonb_typeof(p_request -> 'aggregates') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'Aggregate groups and items must be arrays' USING ERRCODE='invalid_parameter_value';
  END IF;
  IF jsonb_array_length(p_request -> 'aggregates')=0 THEN
    RAISE EXCEPTION 'Aggregate items must not be empty' USING ERRCODE='invalid_parameter_value';
  END IF;

  v_scan := (p_request - ARRAY['group_by','aggregates']) || '{"operation":"scan"}'::jsonb;
  predicate := {{ schema }}.scan_predicates(v_scan,p_columns);
  -- PostgreSQL does not recheck a pushed aggregate input, so every comparison in every tree needs an exact source.
  IF EXISTS (
    SELECT 1 FROM jsonb_path_query(coalesce(p_request -> 'predicates','[]'::jsonb), 'strict $.**') leaf
    WHERE jsonb_typeof(leaf) = 'object' AND leaf ? 'column' AND p_columns ->> (leaf ->> 'column') IS DISTINCT FROM leaf ->> 'type'
  ) THEN
    RAISE EXCEPTION 'Aggregate predicates require exact source capabilities' USING ERRCODE='invalid_parameter_value';
  END IF;

  FOR v_node IN SELECT jsonb_array_elements(p_request -> 'group_by') LOOP
    IF jsonb_typeof(v_node) IS DISTINCT FROM 'object' THEN
      RAISE EXCEPTION 'Aggregate group must be an object' USING ERRCODE='invalid_parameter_value';
    END IF;
    IF jsonb_typeof(v_node -> 'column') IS DISTINCT FROM 'string'
      OR jsonb_typeof(v_node -> 'type') IS DISTINCT FROM 'string'
      OR v_node - ARRAY['column','type'] <> '{}'::jsonb THEN
      RAISE EXCEPTION 'Invalid aggregate group fields' USING ERRCODE='invalid_parameter_value';
    END IF;
    v_column := v_node ->> 'column';
    v_type := v_node ->> 'type';
    IF v_type NOT IN ('bigint','boolean','uuid','date','timestamp','timestamptz','text','numeric') OR p_columns ->> v_column IS DISTINCT FROM v_type THEN
      RAISE EXCEPTION 'Unsupported aggregate group' USING ERRCODE='invalid_parameter_value';
    END IF;
    v_alias := 'c' || v_index;
    -- A numeric key keeps its own scale, because a cast to NUMERIC would round it to three digits.
    v_select := array_append(v_select,format('%s%s AS %I',{{ schema }}.quote_column(v_column),
      CASE WHEN v_type='numeric' THEN '' WHEN v_type='text' THEN '::VARCHAR' ELSE '::'||upper(v_type) END,v_alias));
    v_carriers := array_append(v_carriers,format('r[%L]::text',v_alias));
    v_index := v_index+1;
    v_groups := v_groups+1;
  END LOOP;

  empty_result := ARRAY[]::text[];
  FOR v_node IN SELECT jsonb_array_elements(p_request -> 'aggregates') LOOP
    IF jsonb_typeof(v_node) IS DISTINCT FROM 'object' THEN
      RAISE EXCEPTION 'Aggregate item must be an object' USING ERRCODE='invalid_parameter_value';
    END IF;
    IF jsonb_typeof(v_node -> 'function') IS DISTINCT FROM 'string'
      OR v_node - ARRAY['function','column','type'] <> '{}'::jsonb THEN
      RAISE EXCEPTION 'Invalid aggregate item fields' USING ERRCODE='invalid_parameter_value';
    END IF;
    v_function := v_node ->> 'function';
    IF v_function NOT IN ('count','sum','avg','min','max') THEN
      RAISE EXCEPTION 'Unsupported aggregate function' USING ERRCODE='invalid_parameter_value';
    END IF;

    IF v_node = '{"function":"count"}'::jsonb THEN
      v_expression := 'count(*)';
    ELSE
      IF jsonb_typeof(v_node -> 'column') IS DISTINCT FROM 'string'
        OR jsonb_typeof(v_node -> 'type') IS DISTINCT FROM 'string' THEN
        RAISE EXCEPTION 'Aggregate column and type are required' USING ERRCODE='invalid_parameter_value';
      END IF;
      v_column := v_node ->> 'column';
      v_type := v_node ->> 'type';
      IF v_type NOT IN ('bigint','boolean','uuid','date','timestamp','timestamptz','text','numeric') OR p_columns ->> v_column IS DISTINCT FROM v_type
        OR NOT (v_function = 'count' OR (v_type, v_function) IN (
          ('bigint','sum'),('bigint','avg'),('bigint','min'),('bigint','max'),
          ('date','min'),('date','max'),('timestamp','min'),('timestamp','max'),('timestamptz','min'),('timestamptz','max'),
          ('text','min'),('text','max'),('numeric','sum'),('numeric','avg'),('numeric','min'),('numeric','max'))) THEN
        RAISE EXCEPTION 'Unsupported aggregate input' USING ERRCODE='invalid_parameter_value';
      END IF;
      v_expression := format('%s(%s%s)',CASE WHEN v_function='avg' THEN 'sum' ELSE v_function END,
        {{ schema }}.quote_column(v_column),
        CASE WHEN v_type='numeric' THEN '' WHEN v_type='text' THEN '::VARCHAR' ELSE '::'||upper(v_type) END);
    END IF;

    v_alias := 'c' || v_index;
    v_select := array_append(v_select,format('CAST(%s AS VARCHAR) AS %I',v_expression,v_alias));
    v_carriers := array_append(v_carriers,format('r[%L]::text',v_alias));
    empty_result := array_append(empty_result,CASE WHEN v_function='count' THEN '0' ELSE NULL END);
    IF v_function='avg' THEN
      v_alias := 'n' || v_index;
      v_select := array_append(v_select,format('CAST(count(%s) AS VARCHAR) AS %I',{{ schema }}.quote_column(v_column),v_alias));
      v_counts := array_append(v_counts,format('r[%L]::text',v_alias));
    END IF;
    v_index := v_index+1;
  END LOOP;

  select_list := array_to_string(v_select,', ');
  carrier_list := array_to_string(v_carriers || v_counts,', ');
  group_by := CASE WHEN v_groups=0 THEN '' ELSE ' GROUP BY ' ||
    (SELECT string_agg(n::text,', ' ORDER BY n) FROM generate_series(1,v_groups) n) END;
  IF v_groups<>0 THEN empty_result := NULL; END IF;
  RETURN NEXT;
END
$$;
REVOKE ALL ON FUNCTION {{ schema }}.scan_aggregate(jsonb, jsonb) FROM public;

-- Finalize averages in PostgreSQL so DuckDB never chooses floating-point division.
CREATE OR REPLACE FUNCTION {{ schema }}.finish_aggregate(
    p_request jsonb, p_values text[]
)
RETURNS text[] LANGUAGE plpgsql IMMUTABLE SET search_path = pg_catalog, pg_temp AS $$
DECLARE
  v_groups int := jsonb_array_length(p_request -> 'group_by');
  v_items int := jsonb_array_length(p_request -> 'aggregates');
  v_averages int := (SELECT count(*) FROM jsonb_array_elements(p_request -> 'aggregates') item WHERE item ->> 'function'='avg');
  v_index int := v_groups+1;
  v_count_index int := v_groups+v_items+1;
  v_count bigint;
  v_item jsonb;
  v_result text[];
BEGIN
  IF p_values IS NULL OR array_ndims(p_values)<>1 OR array_lower(p_values,1)<>1
    OR cardinality(p_values)<>v_groups+v_items+v_averages THEN
    RAISE EXCEPTION 'Invalid aggregate carrier width' USING ERRCODE='datatype_mismatch';
  END IF;
  v_result := p_values[1:v_groups+v_items];
  FOR v_item IN SELECT jsonb_array_elements(p_request -> 'aggregates') LOOP
    IF v_item ->> 'function'='avg' THEN
      v_count := p_values[v_count_index]::bigint;
      IF v_count IS NULL OR v_count<0 OR (v_count>0 AND p_values[v_index] IS NULL)
        OR (v_count=0 AND p_values[v_index] IS NOT NULL) THEN
        RAISE EXCEPTION 'Invalid average carrier' USING ERRCODE='datatype_mismatch';
      END IF;
      v_result[v_index] := CASE WHEN v_count=0 THEN NULL ELSE (p_values[v_index]::numeric/v_count::numeric)::text END;
      v_count_index := v_count_index+1;
    END IF;
    v_index := v_index+1;
  END LOOP;
  RETURN v_result;
END
$$;
REVOKE ALL ON FUNCTION {{ schema }}.finish_aggregate(jsonb, text[]) FROM public
