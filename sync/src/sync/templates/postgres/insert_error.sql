{# Persist one structured error event in syncs.error_log. #}
INSERT INTO syncs.error_log (reason, fields)
VALUES (%(reason)s, %(fields)s::jsonb);
