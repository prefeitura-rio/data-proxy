{# Write the facts of one served table to meta for the generic functions. #}
INSERT INTO {{ app_schema }}.meta (
  schema_name, table_name, source_table, scope_path, claim_setting,
  data_path, view, max_rows, column_names, rls_mappings, fallbacks
) VALUES (
  {{ schema_name }}, {{ table_name }}, {{ source_table }}, {{ scope_path }}, {{ claim_setting }},
  {{ data_path }}, {{ duckdb_view }}, {{ max_rows }}, {{ column_names }}::text[], {{ rls_mappings }}::jsonb, {{ fallback_sources }}::jsonb
)
ON CONFLICT (schema_name, table_name) DO UPDATE SET
  source_table = excluded.source_table,
  scope_path = excluded.scope_path,
  claim_setting = excluded.claim_setting,
  data_path = excluded.data_path,
  view = excluded.view,
  max_rows = excluded.max_rows,
  column_names = excluded.column_names,
  rls_mappings = excluded.rls_mappings,
  fallbacks = excluded.fallbacks
