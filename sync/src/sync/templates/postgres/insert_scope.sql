{# Record the schemas that a run and its dump tasks cover. #}
INSERT INTO {{ schema }}.scope (workflow_id, run_id, schema_name, table_name)
SELECT r.workflow_id, r.run_id, r.schema_name, r.table_name
FROM jsonb_to_recordset(%(rows)s::jsonb) AS r (
    workflow_id text, run_id text, schema_name text, table_name text
)
ON CONFLICT DO NOTHING;
