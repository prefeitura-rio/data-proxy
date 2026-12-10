{#
{
  "kind": "template",
  "description": "Render the function behind a table view: check RLS, plan the sources, and read them. The DuckLake source gets the columns and the ORDER BY with the LIMIT that the request allows.",
  "inputs": {
    "schema": "PostgreSQL schema that owns the target objects.",
    "schema_literal": "SQL literal of the schema name, for the schemas claim check.",
    "scope_path": "SQL literal of the ltree path of the table, for the grants of access.policy.",
    "app_schema": "PostgreSQL schema that holds the routing functions.",
    "function": "PostgreSQL function being created.",
    "dl_function": "Private DuckLake helper function.",
    "duckdb_view": "DuckDB view name prepared by the DuckLake helper.",
    "columns": "Structured SQL-safe column metadata. A column with sortable set has a type that DuckDB and PostgreSQL sort the same way.",
    "claim_setting": "SQL literal of the PostgreSQL session setting containing the current claim.",
    "rls_mappings": "SQL literal of the JSON list of unit mappings that rls_where reads.",
    "source_table": "SQL literal name of the source table, as stored in state.",
    "fallbacks": "Ordered list of {name, function, view} records for configured fallback sources.",
    "user_role": "Role that reads the table view and so must run this function.",
    "dollar_tag": "Tag of the dollar quotes, which no value of the mapping holds."
  }
}
#}
{% from "postgres/macros.sql" import
  duckdb_query_select,
  name_array,
  require_permission,
  require_scope,
  return_query_select,
  sql_array
%}
-- noqa: disable=PRS
-- The columns of the lint context render an empty RETURNS TABLE, which is invalid.
CREATE OR REPLACE FUNCTION {{ schema }}.{{ function }}()
RETURNS TABLE(
{% for column in columns %}
{{ column.name }} {{ column.return_type }}{% if not loop.last %}, {% endif %}
{% endfor %}
) AS ${{ dollar_tag }}$
DECLARE
  v_subject text;
  v_where text;
  v_filter jsonb;
  v_columns text[];
  v_tail text;
  v_pinned bigint;
  v_snapshot bigint;
  v_plan record;
  v_sources text[] := ARRAY[]::text[];
BEGIN
{{ require_permission('read_api') }}
{{ require_scope(schema_literal) }}

  v_subject := current_setting({{ claim_setting }}, true);

  v_where := {{ app_schema }}.rls_where(
    {{ schema_literal }}, {{ scope_path }}, v_subject, {{ rls_mappings }}::jsonb, {{ 'true' if fallbacks | length == 0 else 'false' }}
  );
  IF v_where IS NULL THEN
    RETURN;
  END IF;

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
  v_pinned := {{ app_schema }}.requested_snapshot();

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

    v_sources := v_sources || ARRAY[v_plan.name];

    IF v_plan.name = 'ducklake' THEN
      v_snapshot := coalesce(v_pinned, {{ schema }}.snapshot());
      PERFORM {{ schema }}.{{ dl_function }}(
        v_where, v_snapshot::text, v_pinned IS NOT NULL, v_columns, v_tail
      );
      RETURN QUERY EXECUTE $ducklake_{{ dollar_tag }}$
{{ return_query_select(columns) }}
{{ duckdb_query_select(columns, duckdb_view) }}
$ducklake_{{ dollar_tag }}$;
{% for f in fallbacks %}
    ELSIF v_plan.name = '{{ f.name }}' THEN
      PERFORM {{ schema }}.{{ f.function }}(v_where, v_plan.arg);
      RETURN QUERY EXECUTE $fallback_{{ dollar_tag }}$
{{ return_query_select(columns) }}
{{ duckdb_query_select(columns, f.view) }}
$fallback_{{ dollar_tag }}$;
{% endfor %}
    END IF;
  END LOOP;

  PERFORM {{ app_schema }}.set_response_headers(
    {{ app_schema }}.source_label(v_sources),
    v_snapshot
  );
END;
${{ dollar_tag }}$ LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog, {{ schema }}, pg_temp;

REVOKE ALL ON FUNCTION {{ schema }}.{{ function }}() FROM public;
GRANT EXECUTE ON FUNCTION {{ schema }}.{{ function }}() TO {{ user_role }}
