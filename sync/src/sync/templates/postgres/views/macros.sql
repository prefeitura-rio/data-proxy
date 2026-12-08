{#
{
  "kind": "macro",
  "name": "postgres.scan_body",
  "description": "Authorize and route one typed table scan. Only the legacy entry point reads HTTP filters or sets response headers.",
  "inputs": {
    "internal": "Use the strict internal scan contract instead of the legacy HTTP filter.",
    "filter_columns": "SQL literal of trusted source predicate capabilities for internal scans.",
    "schema": "Data schema owning source helpers and the snapshot function.",
    "schema_literal": "SQL literal of the data schema name.",
    "scope_path": "SQL literal of the policy scope for this table.",
    "app_schema": "Private routing schema identifier.",
    "dl_function": "DuckLake source helper identifier.",
    "duckdb_view": "DuckDB intermediate view name.",
    "columns": "SQL-safe typed column metadata.",
    "claim_setting": "SQL literal of the configured subject setting.",
    "rls_mappings": "SQL literal of typed row-policy mappings.",
    "source_table": "SQL literal of the source identity in state.",
    "fallbacks": "Ordered fallback helper records."
  },
  "returns": "The shared PL/pgSQL scan body, using the per-table rendering context."
}
#}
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
{% macro scan_body(internal, aggregate=false) -%}
DECLARE
  v_subject text;
  v_where text;
  v_filter jsonb;
  v_columns text[];
  v_tail text;
  v_pinned bigint;
  v_snapshot bigint;
  v_plan record;
{% if not internal %}
  v_sources text[] := ARRAY[]::text[];
{% else %}
  v_predicate text;
  v_order text;
{% if aggregate %}
  v_aggregate record;
  v_row record;
{% endif %}
{% endif %}
BEGIN
{{ require_permission('read_api') }}
{% if internal %}
{% if aggregate %}
  SELECT * INTO v_aggregate FROM {{ app_schema }}.scan_aggregate(request, {{ filter_columns }}::jsonb);
  v_predicate := v_aggregate.predicate;
{% else %}
  v_predicate := {{ app_schema }}.scan_predicates(request, {{ filter_columns }}::jsonb);
  v_order := {{ app_schema }}.scan_order(request, {{ filter_columns }}::jsonb);
{% endif %}
{% if fallbacks %}
{% if aggregate %}
  RAISE EXCEPTION 'Aggregate scans require a single source' USING ERRCODE = 'invalid_parameter_value';
{% endif %}
  IF v_order IS NOT NULL THEN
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
    {{ schema_literal }}, {{ scope_path }}, v_subject, {{ rls_mappings }}::jsonb, {{ 'true' if fallbacks | length == 0 else 'false' }}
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

{% if internal %}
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
      {{ name_array(fallbacks | map(attribute='name')) }},
      v_pinned IS NOT NULL
    )
  LOOP
    IF NOT v_plan.use THEN
      CONTINUE;
    END IF;

{% if not internal %}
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
{% elif internal %}
      RETURN QUERY EXECUTE format($ducklake_query$
{{ return_query_select(columns) }}
    FROM duckdb.query(%L) r
$ducklake_query$, {{ sql_literal(duckdb_select(columns, duckdb_view)) }} || ' ' || coalesce(v_order, ''));
{% else %}
      RETURN QUERY EXECUTE $ducklake_query$
{{ return_query_select(columns) }}
{{ duckdb_query_select(columns, duckdb_view) }}
$ducklake_query$;
{% endif %}
{% for f in fallbacks %}
    ELSIF v_plan.name = '{{ f.name }}' THEN
      PERFORM {{ schema }}.{{ f.function }}(v_where, v_plan.arg);
      RETURN QUERY EXECUTE $fallback_query$
{{ return_query_select(columns) }}
{{ duckdb_query_select(columns, f.view) }}
$fallback_query$;
{% endfor %}
    END IF;
  END LOOP;

{% if not internal %}
  PERFORM {{ app_schema }}.set_response_headers(
    {{ app_schema }}.source_label(v_sources),
    v_snapshot
  );
{% endif %}
END;
{%- endmacro %}
