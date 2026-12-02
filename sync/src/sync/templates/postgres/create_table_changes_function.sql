{#
{
  "kind": "template",
  "description": "Render a read-only DuckLake table change-feed function.",
  "inputs": {
    "schema": "PostgreSQL schema that owns the function.",
    "schema_literal": "SQL literal of the schema name, for the schemas claim check.",
    "function": "PostgreSQL function being created or called.",
    "table_name": "SQL literal table name passed to dl.table_changes.",
    "duckdb_view": "DuckDB intermediate view name.",
    "columns": "Structured SQL-safe column metadata.",
    "claim_setting": "PostgreSQL session setting containing the current claim.",
    "rls_mappings": "Unit mappings used to build the access-policy predicate.",
    "metadata_schema": "Schema of the catalog database that holds the DuckLake tables.",
    "data_path": "S3 data path for the DuckLake attachment.",
    "user_role": "Role allowed to execute the function.",
    "dollar_tag": "Tag of the dollar quotes, which no value of the mapping holds."
  }
}
#}
-- noqa: disable=PRS
-- The lint context renders the column loops without columns, which is invalid.
{% from "postgres/macros.sql" import
  rls_where_clause, column_projection, ducklake_attach, require_permission,
  require_scope %}
CREATE OR REPLACE FUNCTION {{ schema }}.{{ function }}(
  start_snapshot bigint,
  end_snapshot bigint DEFAULT NULL
)
RETURNS TABLE(
  change_snapshot_id bigint,
  change_row_id bigint,
  change_type text,
{% for column in columns %}
  {{ column.name }} {{ column.return_type }}{% if not loop.last %},{% endif %}
{% endfor %}
) AS ${{ dollar_tag }}$
DECLARE
  v_subject text;
  v_where text;
  v_end_snapshot bigint;
BEGIN
{{ require_permission('read_ducklake') }}
{{ require_scope(schema_literal) }}

{{ ducklake_attach(metadata_schema, data_path) }}

  v_subject := current_setting('{{ claim_setting }}', true);

{{ rls_where_clause(schema, schema_literal, rls_mappings, true) }}
  IF v_where IS NULL THEN
    RETURN;
  END IF;

  IF end_snapshot IS NULL THEN
    SELECT r['id']::bigint INTO v_end_snapshot
    FROM duckdb.query('SELECT id FROM "dl_{{ metadata_schema }}".current_snapshot()') r;
  ELSE
    v_end_snapshot := end_snapshot;
  END IF;

  PERFORM duckdb.raw_query(
    'CREATE OR REPLACE VIEW {{ duckdb_view }} AS '
    || 'SELECT snapshot_id AS change_snapshot_id, '
    || 'rowid AS change_row_id, change_type, '
    || '{{ column_projection(columns) }} '
    || 'FROM "dl_{{ metadata_schema }}".table_changes({{ table_name }}, '
    || start_snapshot::text || ', ' || v_end_snapshot::text || ') ' || v_where
  );

  RETURN QUERY
  SELECT
    r['change_snapshot_id']::bigint,
    r['change_row_id']::bigint,
    r['change_type']::text,
{% for column in columns %}
    r[{{ column.key }}]::{{ 'text' if column.is_json else column.pg_type }} AS {{ column.name }}{% if not loop.last %},{% endif %}
{% endfor %}
  FROM duckdb.query(
    'SELECT change_snapshot_id, change_row_id, change_type, '
    || '{{ column_projection(columns) }} '
    || 'FROM {{ duckdb_view }}'
  ) r;
END;
${{ dollar_tag }}$ LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog, {{ schema }}, pg_temp;

GRANT EXECUTE ON FUNCTION {{ schema }}.{{ function }}(bigint, bigint) TO {{ user_role }};
