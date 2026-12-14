{# Insert one grant into access.policies. #}
INSERT INTO access.policies (subject, scope, unit_type, unit_id)
VALUES (%(subject)s, %(scope)s::ltree, %(unit_type)s, %(unit_id)s)
