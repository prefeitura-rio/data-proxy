-- Register the PostgreSQL planner and executor callbacks.
CREATE FUNCTION pg_data_proxy_handler() RETURNS fdw_handler
AS 'MODULE_PATHNAME' LANGUAGE C STRICT;

-- Validate trusted foreign-table configuration before it reaches execution.
CREATE FUNCTION pg_data_proxy_validator(text[], oid) RETURNS void
AS 'MODULE_PATHNAME' LANGUAGE C STRICT;

CREATE FOREIGN DATA WRAPPER PG_DATA_PROXY
HANDLER PG_DATA_PROXY_HANDLER VALIDATOR PG_DATA_PROXY_VALIDATOR;
