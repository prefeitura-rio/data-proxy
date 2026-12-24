{# Call the migration-owned upsert state operation. #}
SELECT syncs.write_state(%(table_name)s, %(state)s::jsonb);
