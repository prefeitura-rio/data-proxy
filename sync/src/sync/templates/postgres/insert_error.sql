{# Persist one structured error event in dp.errors. #}
INSERT INTO {{ schema }}.errors (reason, fields)
VALUES (%(reason)s, %(fields)s::jsonb);
