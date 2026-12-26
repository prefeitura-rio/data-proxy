-- Register the PostgreSQL planner and executor callbacks.
CREATE FUNCTION pg_data_proxy_handler() RETURNS fdw_handler
AS 'MODULE_PATHNAME' LANGUAGE C STRICT;

-- Validate trusted foreign-table configuration before it reaches execution.
CREATE FUNCTION pg_data_proxy_validator(text[], oid) RETURNS void
AS 'MODULE_PATHNAME' LANGUAGE C STRICT;

CREATE FOREIGN DATA WRAPPER pg_data_proxy
HANDLER pg_data_proxy_handler VALIDATOR pg_data_proxy_validator;
