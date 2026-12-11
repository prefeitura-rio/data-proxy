{# Authorize and route one typed table scan. #}
{% from "postgres/macros.sql" import
  duckdb_query_select,
  duckdb_select,
  name_array,
  require_permission,
  require_scope,
  return_query_select,
  sql_literal
%}
{% macro scan_body(aggregate=false) -%}
DECLARE
  v_subject text;
  v_where text;
  v_pinned bigint;
  v_snapshot bigint;
  v_plan record;
  v_predicate text;
  v_order text;
  v_limit text;
{% if aggregate %}
  v_aggregate record;
  v_row record;
{% endif %}
BEGIN
{{ require_permission('read_api') }}
{% if aggregate %}
  SELECT * INTO v_aggregate FROM {{ app_schema }}.scan_aggregate(request, {{ filter_columns }}::jsonb);
  v_predicate := v_aggregate.predicate;
{% else %}
  v_predicate := {{ app_schema }}.scan_predicates(request, {{ filter_columns }}::jsonb);
  v_order := {{ app_schema }}.scan_order(request, {{ filter_columns }}::jsonb);
  v_limit := {{ app_schema }}.scan_limit(request, {{ filter_columns }}::jsonb);
{% endif %}
{% if fallback_sources %}
{% if aggregate %}
  RAISE EXCEPTION 'Aggregate scans require a single source' USING ERRCODE = 'invalid_parameter_value';
{% endif %}
  IF v_order IS NOT NULL OR v_limit IS NOT NULL THEN
    RAISE EXCEPTION 'Ordered scans require a single source' USING ERRCODE = 'invalid_parameter_value';
  END IF;
{% endif %}
{% if aggregate %}
  IF NOT rbac.mine({{ schema_literal }}) THEN
    IF v_aggregate.empty_result IS NOT NULL THEN
      result := v_aggregate.empty_result;
      RETURN NEXT;
    END IF;
    RETURN;
  END IF;
{% else %}
{{ require_scope(schema_literal) }}
{% endif %}

  v_subject := current_setting({{ claim_setting }}, true);

  v_where := {{ app_schema }}.rls_where(
    {{ schema_literal }}, {{ scope_path }}, v_subject, {{ rls_mappings }}::jsonb, {{ 'true' if fallback_sources | length == 0 else 'false' }}
  );
  IF v_where IS NULL THEN
{% if aggregate %}
    IF v_aggregate.empty_result IS NOT NULL THEN
      result := v_aggregate.empty_result;
      RETURN NEXT;
    END IF;
{% endif %}
    RETURN;
  END IF;

  v_where := {{ app_schema }}.and_where(v_where, v_predicate);
  v_pinned := {{ app_schema }}.requested_snapshot();

  -- Append every selected source locally. PostgreSQL owns the global sort,
  -- aggregate and limit for fallback tables, so no source can truncate input.
  FOR v_plan IN
    SELECT * FROM {{ app_schema }}.plan_sources(
      {{ source_table }},
      {{ name_array(fallback_sources | map(attribute='name')) }},
      v_pinned IS NOT NULL
    )
  LOOP
    IF NOT v_plan.use THEN
      CONTINUE;
    END IF;

    IF v_plan.name = 'ducklake' THEN
      v_snapshot := coalesce(v_pinned, {{ schema }}.snapshot());
      PERFORM {{ schema }}.{{ dl_function }}(
        v_where, v_snapshot::text, v_pinned IS NOT NULL
      );
{% if aggregate %}
      FOR v_row IN EXECUTE format($aggregate_query$
        SELECT ARRAY[%s]::text[] AS values FROM duckdb.query(%L) r
$aggregate_query$, v_aggregate.carrier_list,
        'SELECT ' || v_aggregate.select_list || ' FROM {{ duckdb_view }}' || v_aggregate.group_by)
      LOOP
        result := {{ app_schema }}.finish_aggregate(request, v_row.values);
        RETURN NEXT;
      END LOOP;
{% else %}
      RETURN QUERY EXECUTE format($ducklake_query$
{{ return_query_select(columns) }}
    FROM duckdb.query(%L) r
$ducklake_query$, {{ sql_literal(duckdb_select(columns, duckdb_view)) }} || ' ' || coalesce(v_order, '') || ' ' || coalesce(v_limit, ''));
{% endif %}
{% for f in fallback_sources %}
    ELSIF v_plan.name = '{{ f.name }}' THEN
      PERFORM {{ schema }}.{{ f.function }}(v_where, v_plan.arg);
      RETURN QUERY EXECUTE $fallback_query$
{{ return_query_select(columns) }}
{{ duckdb_query_select(columns, f.view) }}
$fallback_query$;
{% endfor %}
    END IF;
  END LOOP;
END;
{%- endmacro %}
