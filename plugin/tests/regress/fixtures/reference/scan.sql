{# Validate internal scan candidates and render exact predicates. #}
-- Require the version of the request that this reader understands. The plugin and
-- the readers deploy at different
-- times, so a request in another version fails here, before any predicate or order
-- is read.
CREATE OR REPLACE FUNCTION {{ schema }}.require_request_version(p_request jsonb)
RETURNS void
LANGUAGE plpgsql IMMUTABLE
SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  IF jsonb_typeof(p_request) IS DISTINCT FROM 'object' OR coalesce(p_request -> 'version' NOT IN ('3'::jsonb, '4'::jsonb), true) THEN
    RAISE EXCEPTION 'Unsupported request version: got %, expected 3 or 4',
      CASE WHEN jsonb_typeof(p_request) = 'object' THEN coalesce((p_request -> 'version')::text, 'none') ELSE 'none' END
      USING ERRCODE = 'invalid_parameter_value';
  END IF;
END;
$$;
REVOKE ALL ON FUNCTION {{ schema }}.require_request_version(jsonb) FROM public;

-- The shape of a date, timestamp or timestamptz value. PostgreSQL decides the rest:
-- pg_input_is_valid has already run.
CREATE OR REPLACE FUNCTION {{ schema }}.temporal_pattern(p_kind text) RETURNS text
LANGUAGE sql IMMUTABLE
SET search_path = pg_catalog, pg_temp AS $$
  SELECT CASE p_kind
    WHEN 'date' THEN '^[0-9]{4}-[0-9]{2}-[0-9]{2}$'
    WHEN 'timestamp' THEN '^[0-9]{4}-[0-9]{2}-[0-9]{2}[T ][0-9]{2}:[0-9]{2}:[0-9]{2}([.][0-9]+)?$'
    ELSE '^[0-9]{4}-[0-9]{2}-[0-9]{2}[T ][0-9]{2}:[0-9]{2}:[0-9]{2}([.][0-9]+)?(Z|[+-][0-9]{2}(:?[0-9]{2})?)$'
  END
$$;
REVOKE ALL ON FUNCTION {{ schema }}.temporal_pattern(text) FROM public;

-- Render one predicate node as DuckDB SQL: a comparison, or AND, OR and NOT over
-- child nodes. It returns NULL when a
-- comparison has a source column of another type. One such comparison drops its
-- whole top-level node and never a
-- branch, so an OR never loses a branch and a NOT never turns a dropped term into a
-- stricter filter.
CREATE OR REPLACE FUNCTION {{ schema }}.scan_condition(
  p_node jsonb, p_columns jsonb, p_depth integer
) RETURNS text
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, {{ schema }}, pg_temp AS $$
DECLARE
  v_child jsonb;
  v_part text;
  v_parts text[] := ARRAY[]::text[];
  v_dropped boolean := false;
  v_op text;
  v_column text;
  v_kind text;
  v_operator text;
  v_comparator text;
  v_value text;
  v_condition text;
  v_array boolean;
  v_elements jsonb;
  v_element jsonb;
  v_literals text[];
BEGIN
  IF p_depth > 32 THEN
    RAISE EXCEPTION 'Scan predicate is too deep' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  IF jsonb_typeof(p_node) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION 'Scan predicate must be an object' USING ERRCODE = 'invalid_parameter_value';
  END IF;

  IF p_node ? 'op' THEN
    v_op := p_node ->> 'op';
    IF jsonb_typeof(p_node -> 'op') IS DISTINCT FROM 'string'
      OR p_node - ARRAY['op', 'args'] <> '{}'::jsonb
      OR v_op NOT IN ('and', 'or', 'not')
      OR jsonb_typeof(p_node -> 'args') IS DISTINCT FROM 'array'
      OR jsonb_array_length(p_node -> 'args') = 0
      OR (v_op = 'not' AND jsonb_array_length(p_node -> 'args') <> 1) THEN
      RAISE EXCEPTION 'Invalid scan predicate tree' USING ERRCODE = 'invalid_parameter_value';
    END IF;
    FOR v_child IN SELECT jsonb_array_elements(p_node -> 'args') LOOP
      v_part := {{ schema }}.scan_condition(v_child, p_columns, p_depth + 1);
      IF v_part IS NULL THEN
        v_dropped := true;
      ELSE
        v_parts := array_append(v_parts, v_part);
      END IF;
    END LOOP;
    IF v_dropped THEN
      RETURN NULL;
    END IF;
    RETURN CASE v_op
      WHEN 'not' THEN format('(NOT %s)', v_parts[1])
      ELSE '(' || array_to_string(v_parts, CASE v_op WHEN 'and' THEN ' AND ' ELSE ' OR ' END) || ')'
    END;
  END IF;

  IF jsonb_typeof(p_node -> 'column') IS DISTINCT FROM 'string'
    OR jsonb_typeof(p_node -> 'operator') IS DISTINCT FROM 'string'
    OR jsonb_typeof(p_node -> 'type') IS DISTINCT FROM 'string'
    OR p_node - ARRAY['column', 'operator', 'type', 'value'] <> '{}'::jsonb THEN
    RAISE EXCEPTION 'Invalid scan predicate fields' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  v_column := p_node ->> 'column';
  v_kind := p_node ->> 'type';
  v_operator := p_node ->> 'operator';
  v_value := p_node ->> 'value';
  IF NOT p_columns ? v_column OR v_kind NOT IN ('bigint', 'boolean', 'uuid', 'date', 'timestamp', 'timestamptz', 'text', 'numeric') THEN
    RAISE EXCEPTION 'Unsupported scan column or type' USING ERRCODE = 'invalid_parameter_value';
  END IF;

  IF v_operator IN ('is_null', 'is_not_null') THEN
    IF p_node ? 'value' THEN
      RAISE EXCEPTION 'NULL tests do not accept a value' USING ERRCODE = 'invalid_parameter_value';
    END IF;
    v_condition := format('%s IS %sNULL', {{ schema }}.quote_column(v_column),
      CASE WHEN v_operator = 'is_null' THEN '' ELSE 'NOT ' END);
  ELSE
    v_comparator := CASE v_operator
      WHEN 'eq' THEN '=' WHEN 'neq' THEN '<>'
      WHEN 'lt' THEN '<' WHEN 'lte' THEN '<='
      WHEN 'gt' THEN '>' WHEN 'gte' THEN '>='
      WHEN 'eq_any' THEN 'IN' WHEN 'neq_all' THEN 'NOT IN'
      WHEN 'distinct' THEN 'IS DISTINCT FROM'
    END;
    IF v_comparator IS NULL OR NOT p_node ? 'value'
      OR (v_kind IN ('boolean', 'uuid') AND v_operator NOT IN ('eq', 'neq', 'eq_any', 'neq_all', 'distinct')) THEN
      RAISE EXCEPTION 'Unsupported scan comparison' USING ERRCODE = 'invalid_parameter_value';
    END IF;

    v_array := v_operator IN ('eq_any', 'neq_all');
    IF v_array THEN
      IF jsonb_typeof(p_node -> 'value') NOT IN ('array', 'null') THEN
        RAISE EXCEPTION 'Invalid scan array' USING ERRCODE = 'invalid_parameter_value';
      END IF;
      v_elements := CASE WHEN v_value IS NULL THEN '[]'::jsonb ELSE p_node -> 'value' END;
    ELSE
      v_elements := jsonb_build_array(p_node -> 'value');
    END IF;

    v_literals := ARRAY[]::text[];
    FOR v_element IN SELECT jsonb_array_elements(v_elements) LOOP
      v_value := v_element #>> '{}';
      IF v_value IS NOT NULL THEN
        IF v_kind = 'bigint' THEN
          IF jsonb_typeof(v_element) <> 'string'
            OR v_value !~ '^-?(0|[1-9][0-9]*)$'
            OR NOT pg_input_is_valid(v_value, 'bigint') THEN
            RAISE EXCEPTION 'Invalid scan integer' USING ERRCODE = 'invalid_parameter_value';
          END IF;
        ELSIF v_kind = 'uuid' THEN
          IF jsonb_typeof(v_element) <> 'string'
            OR v_value !~ '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' THEN
            RAISE EXCEPTION 'Invalid scan uuid' USING ERRCODE = 'invalid_parameter_value';
          END IF;
        ELSIF v_kind = 'text' THEN
          IF jsonb_typeof(v_element) <> 'string' OR octet_length(v_value) > 255 THEN
            RAISE EXCEPTION 'Invalid scan text' USING ERRCODE = 'invalid_parameter_value';
          END IF;
        ELSIF v_kind = 'numeric' THEN
          IF jsonb_typeof(v_element) <> 'string'
            OR v_value !~ '^-?[0-9]+([.][0-9]+)?$'
            OR length(translate(v_value, '-.', '')) > 18 THEN
            RAISE EXCEPTION 'Invalid scan numeric' USING ERRCODE = 'invalid_parameter_value';
          END IF;
        ELSIF v_kind IN ('date', 'timestamp', 'timestamptz') THEN
          IF jsonb_typeof(v_element) <> 'string'
            OR NOT pg_input_is_valid(v_value, v_kind)
            OR v_value !~ {{ schema }}.temporal_pattern(v_kind) THEN
            RAISE EXCEPTION 'Invalid scan temporal value' USING ERRCODE = 'invalid_parameter_value';
          END IF;
        ELSIF jsonb_typeof(v_element) <> 'boolean' THEN
          RAISE EXCEPTION 'Invalid scan Boolean' USING ERRCODE = 'invalid_parameter_value';
        END IF;
      END IF;
      -- A numeric literal stays a bare number, so DuckDB keeps its exact scale. A text literal doubles its quotes.
      v_literals := array_append(v_literals, CASE
        WHEN v_value IS NULL THEN format('NULL::%s', CASE WHEN v_kind = 'numeric' THEN 'DECIMAL(18,0)' ELSE upper(v_kind) END)
        WHEN v_kind = 'numeric' THEN v_value
        WHEN v_kind = 'text' THEN '''' || replace(v_value, '''', '''''') || '''::VARCHAR'
        ELSE format('%L::%s', v_value, upper(v_kind)) END);
    END LOOP;

    IF v_array THEN
      IF p_node -> 'value' = 'null'::jsonb THEN
        v_condition := 'NULL::BOOLEAN';
      ELSIF cardinality(v_literals) = 0 THEN
        v_condition := CASE WHEN v_operator = 'eq_any' THEN 'FALSE' ELSE 'TRUE' END;
      ELSE
        v_condition := format('%s %s (%s)', {{ schema }}.quote_column(v_column),
          v_comparator, array_to_string(v_literals, ', '));
      END IF;
    ELSE
      v_condition := format('%s %s %s', {{ schema }}.quote_column(v_column),
        v_comparator, v_literals[1]);
    END IF;
  END IF;

  -- A mismatched source representation must keep filtering in PostgreSQL.
  IF p_columns ->> v_column IS DISTINCT FROM v_kind THEN
    RETURN NULL;
  END IF;
  RETURN '(' || v_condition || ')';
END;
$$;
REVOKE ALL ON FUNCTION {{ schema }}.scan_condition(jsonb, jsonb, integer) FROM public;

-- Render safe hints; PostgreSQL retains every original qualification.
CREATE OR REPLACE FUNCTION {{ schema }}.scan_predicates(
  p_request jsonb, p_columns jsonb
) RETURNS text
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, {{ schema }}, pg_temp AS $$
BEGIN
  IF jsonb_typeof(p_request) IS DISTINCT FROM 'object' THEN
    RAISE EXCEPTION 'Internal scan request must be an object' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  PERFORM {{ schema }}.require_request_version(p_request);
  IF p_request -> 'operation' IS DISTINCT FROM '"scan"'::jsonb
    OR p_request - ARRAY['operation', 'version', 'predicates', 'order_by', 'limit'] <> '{}'::jsonb THEN
    RAISE EXCEPTION 'Unsupported internal scan request' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  IF NOT p_request ? 'predicates' THEN
    RETURN NULL;
  END IF;
  IF jsonb_typeof(p_request -> 'predicates') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'Scan predicates must be an array' USING ERRCODE = 'invalid_parameter_value';
  END IF;

  RETURN (
    SELECT string_agg(condition, ' AND ' ORDER BY node.position)
    FROM jsonb_array_elements(p_request -> 'predicates') WITH ORDINALITY AS node(value, position)
    CROSS JOIN LATERAL (SELECT {{ schema }}.scan_condition(node.value, p_columns, 1) AS condition) AS rendered
    WHERE condition IS NOT NULL
  );
END;
$$;
REVOKE ALL ON FUNCTION {{ schema }}.scan_predicates(jsonb, jsonb) FROM public;

-- Establish a complete ordering or fail before the executor reads any rows.
CREATE OR REPLACE FUNCTION {{ schema }}.scan_order(
  p_request jsonb, p_columns jsonb
) RETURNS text
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, {{ schema }}, pg_temp AS $$
DECLARE
  v_node jsonb;
  v_column text;
  v_kind text;
  v_direction text;
  v_nulls text;
  v_parts text[] := ARRAY[]::text[];
BEGIN
  PERFORM {{ schema }}.require_request_version(p_request);
  IF NOT p_request ? 'order_by' THEN
    RETURN NULL;
  END IF;

  IF jsonb_typeof(p_request -> 'order_by') IS DISTINCT FROM 'array' THEN
    RAISE EXCEPTION 'Scan ordering must be an array' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  IF jsonb_array_length(p_request -> 'order_by') = 0 THEN
    RAISE EXCEPTION 'Scan ordering must not be empty' USING ERRCODE = 'invalid_parameter_value';
  END IF;

  FOR v_node IN SELECT jsonb_array_elements(p_request -> 'order_by') LOOP
    IF jsonb_typeof(v_node) IS DISTINCT FROM 'object' THEN
      RAISE EXCEPTION 'Scan ordering key must be an object' USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF jsonb_typeof(v_node -> 'column') IS DISTINCT FROM 'string'
      OR jsonb_typeof(v_node -> 'type') IS DISTINCT FROM 'string'
      OR jsonb_typeof(v_node -> 'direction') IS DISTINCT FROM 'string'
      OR jsonb_typeof(v_node -> 'nulls') IS DISTINCT FROM 'string'
      OR v_node - ARRAY['column', 'type', 'direction', 'nulls'] <> '{}'::jsonb THEN
      RAISE EXCEPTION 'Invalid scan ordering fields' USING ERRCODE = 'invalid_parameter_value';
    END IF;

    v_column := v_node ->> 'column';
    v_kind := v_node ->> 'type';
    v_direction := v_node ->> 'direction';
    v_nulls := v_node ->> 'nulls';

    IF v_kind NOT IN ('bigint', 'boolean', 'uuid', 'date', 'timestamp', 'timestamptz', 'text', 'numeric')
      OR p_columns ->> v_column IS DISTINCT FROM v_kind
      OR v_direction NOT IN ('asc', 'desc') OR v_nulls NOT IN ('first', 'last') THEN
      RAISE EXCEPTION 'Unsupported scan ordering key' USING ERRCODE = 'invalid_parameter_value';
    END IF;

    -- A numeric column keeps its own scale, because a cast to NUMERIC would round it to three digits.
    v_parts := array_append(v_parts, format('%s%s %s NULLS %s',
      {{ schema }}.quote_column(v_column),
      CASE WHEN v_kind = 'numeric' THEN '' ELSE '::' || upper(v_kind) END,
      CASE WHEN v_direction = 'asc' THEN 'ASC' ELSE 'DESC' END,
      CASE WHEN v_nulls = 'first' THEN 'FIRST' ELSE 'LAST' END));
  END LOOP;

  RETURN 'ORDER BY ' || array_to_string(v_parts, ', ');
END;
$$;
REVOKE ALL ON FUNCTION {{ schema }}.scan_order(jsonb, jsonb) FROM public;

-- Bound the rows that the source reads. The plugin sends a limit only for a total
-- order and exact predicates. This reader
-- returns NULL when a predicate drops for a source type mismatch, because PostgreSQL
-- then filters after the cut and a
-- cut before that filter would lose rows.
CREATE OR REPLACE FUNCTION {{ schema }}.scan_limit(
  p_request jsonb, p_columns jsonb
) RETURNS text
LANGUAGE plpgsql STABLE
SET search_path = pg_catalog, {{ schema }}, pg_temp AS $$
DECLARE
  v_node jsonb;
BEGIN
  PERFORM {{ schema }}.require_request_version(p_request);
  IF NOT p_request ? 'limit' THEN
    RETURN NULL;
  END IF;
  IF jsonb_typeof(p_request -> 'limit') IS DISTINCT FROM 'number'
    OR (p_request ->> 'limit') !~ '^(0|[1-9][0-9]*)$'
    OR NOT pg_input_is_valid(p_request ->> 'limit', 'bigint')
    OR p_request -> 'operation' IS DISTINCT FROM '"scan"'::jsonb
    OR NOT p_request ? 'order_by' THEN
    RAISE EXCEPTION 'Invalid scan limit' USING ERRCODE = 'invalid_parameter_value';
  END IF;
  FOR v_node IN SELECT jsonb_array_elements(coalesce(p_request -> 'predicates', '[]'::jsonb)) LOOP
    IF {{ schema }}.scan_condition(v_node, p_columns, 1) IS NULL THEN
      RETURN NULL;
    END IF;
  END LOOP;
  RETURN 'LIMIT ' || (p_request ->> 'limit');
END;
$$;
REVOKE ALL ON FUNCTION {{ schema }}.scan_limit(jsonb, jsonb) FROM public;
