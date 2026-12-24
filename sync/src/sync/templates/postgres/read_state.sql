{# Call the migration-owned read state operation. #}
SELECT * FROM syncs.read_state(%(table_name)s);
