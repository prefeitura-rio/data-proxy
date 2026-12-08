{# Upsert committed state for one table into data-proxy.state. #}
INSERT INTO {{ schema }}.state (table_name, state)
VALUES (%(table_name)s, %(state)s::jsonb)
ON CONFLICT (table_name) DO UPDATE
SET state = EXCLUDED.state;
