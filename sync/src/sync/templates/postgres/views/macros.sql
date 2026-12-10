{# Authorize and route one typed table scan. #}
{% from "postgres/macros.sql" import
  duckdb_query_select,
  duckdb_select,
  name_array,
  require_permission,
  require_scope,
  return_query_select,
  sql_array,
  sql_literal
%}
{% macro scan_body(internal_scan, aggregate=false) -%}
DECLARE
  v_subject text;
  v_where text;
  v_filter jsonb;
  v_columns text[];
  v_tail text;
  v_pinned bigint;
  v_snapshot bigint;
  v_plan record;
{% if not internal_scan %}
  v_sources text[] := ARRAY[]::text[];
{% else %}
  v_predicate text;
  v_order text;
  v_limit text;
{% if aggregate %}
  v_aggregate record;
  v_row record;
{% endif %}
{% endif %}
BEGIN
{{ require_permission('read_api') }}
{% if internal_scan %}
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

{% if internal_scan %}
  v_where := {{ app_schema }}.and_where(v_where, v_predicate);
{% else %}
  v_filter := {{ app_schema }}.request_filter();
  v_where := {{ app_schema }}.and_where(
    v_where,
    {{ app_schema }}.render_dl_where(
      v_filter,
      {{ sql_array(columns | map(attribute='key')) }}
    )
  );
  v_columns := {{ app_schema }}.render_dl_columns(
    v_filter,
    {{ sql_array(columns | map(attribute='key')) }}
  );
  v_tail := {{ app_schema }}.render_dl_tail(
    v_filter,
    {{ sql_array(columns | selectattr('sortable') | map(attribute='key')) }}
  );
{% endif %}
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

{% if not internal_scan %}
    v_sources := v_sources || ARRAY[v_plan.name];
{% endif %}

    IF v_plan.name = 'ducklake' THEN
      v_snapshot := coalesce(v_pinned, {{ schema }}.snapshot());
      PERFORM {{ schema }}.{{ dl_function }}(
        v_where, v_snapshot::text, v_pinned IS NOT NULL, v_columns, v_tail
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
{% elif internal_scan %}
      RETURN QUERY EXECUTE format($ducklake_query$
{{ return_query_select(columns) }}
    FROM duckdb.query(%L) r
$ducklake_query$, {{ sql_literal(duckdb_select(columns, duckdb_view)) }} || ' ' || coalesce(v_order, '') || ' ' || coalesce(v_limit, ''));
{% else %}
      RETURN QUERY EXECUTE $ducklake_query$
{{ return_query_select(columns) }}
{{ duckdb_query_select(columns, duckdb_view) }}
$ducklake_query$;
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

{% if not internal_scan %}
  PERFORM {{ app_schema }}.set_response_headers(
    {{ app_schema }}.source_label(v_sources),
    v_snapshot
  );
{% endif %}
END;
{%- endmacro %}
