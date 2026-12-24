{% from "postgres/macros.sql" import sql_literal %}
-- Execute the actual migration text atomically for incompatible-installation checks.
CREATE FUNCTION plugin_install.apply_up() RETURNS void LANGUAGE plpgsql AS $apply_install$
BEGIN
  EXECUTE {{ sql_literal(up) }};
END
$apply_install$;
