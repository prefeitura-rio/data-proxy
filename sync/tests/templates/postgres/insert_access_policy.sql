{# Insert one grant into access.policies. #}
INSERT INTO access.policies (subject, scope, attribute, value)
VALUES (%(subject)s, %(scope)s::ltree, %(attribute)s, %(value)s)
