-- Native fixture for registry, dispatch, configuration and publication tests.
CREATE SCHEMA plugin_test;
COMMENT ON SCHEMA plugin_test IS 'Private helpers for core integration tests';
GRANT USAGE ON SCHEMA plugin_test TO "user";
INSERT INTO access.policies(subject, scope, unit_type, unit_id)
VALUES ('all', 'default.plugin', '*', '*');
