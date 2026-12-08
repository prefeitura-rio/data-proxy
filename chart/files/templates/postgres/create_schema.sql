{# Create one application schema when it is absent, and let the request role use it. #}
CREATE SCHEMA IF NOT EXISTS {{ schema }};
GRANT USAGE ON SCHEMA {{ schema }} TO {{ user_role }}
