-- +goose Up
-- Remove obsolete routing functions that no served object calls.
-- Older sync workers recreate their helpers after rollback.

-- The release removes an obsolete private interface or replaces its signature.
-- squawk-ignore ban-drop-function
DROP FUNCTION IF EXISTS data_proxy.request_filter();

-- The release removes an obsolete private interface or replaces its signature.
-- squawk-ignore ban-drop-function
DROP FUNCTION IF EXISTS data_proxy.render_comparison(jsonb, text[]);

-- The release removes an obsolete private interface or replaces its signature.
-- squawk-ignore ban-drop-function
DROP FUNCTION IF EXISTS data_proxy.render_group(jsonb, text[]);

-- The release removes an obsolete private interface or replaces its signature.
-- squawk-ignore ban-drop-function
DROP FUNCTION IF EXISTS data_proxy.render_filter_node(jsonb, text[]);

-- The release removes an obsolete private interface or replaces its signature.
-- squawk-ignore ban-drop-function
DROP FUNCTION IF EXISTS data_proxy.render_dl_where(jsonb, text[]);

-- The release removes an obsolete private interface or replaces its signature.
-- squawk-ignore ban-drop-function
DROP FUNCTION IF EXISTS data_proxy.render_dl_columns(jsonb, text[]);

-- The release removes an obsolete private interface or replaces its signature.
-- squawk-ignore ban-drop-function
DROP FUNCTION IF EXISTS data_proxy.render_dl_tail(jsonb, text[]);

-- The release removes an obsolete private interface or replaces its signature.
-- squawk-ignore ban-drop-function
DROP FUNCTION IF EXISTS data_proxy.project_columns(text[], text[]);

-- The release removes an obsolete private interface or replaces its signature.
-- squawk-ignore ban-drop-function
DROP FUNCTION IF EXISTS data_proxy.plan_aggregate_group(jsonb, jsonb);

-- The release removes an obsolete private interface or replaces its signature.
-- squawk-ignore ban-drop-function
DROP FUNCTION IF EXISTS data_proxy.plan_aggregate_duckdb_order(jsonb, jsonb);

-- The release removes an obsolete private interface or replaces its signature.
-- squawk-ignore ban-drop-function
DROP FUNCTION IF EXISTS data_proxy.plan_aggregate_tail(jsonb, jsonb, bigint, bigint);

-- The release removes an obsolete private interface or replaces its signature.
-- squawk-ignore ban-drop-function
DROP FUNCTION IF EXISTS data_proxy.plan_aggregate_order(jsonb, jsonb);

-- The release removes an obsolete private interface or replaces its signature.
-- squawk-ignore ban-drop-function
DROP FUNCTION IF EXISTS data_proxy.plan_aggregate_items(jsonb, jsonb);

-- The release removes an obsolete private interface or replaces its signature.
-- squawk-ignore ban-drop-function
DROP FUNCTION IF EXISTS data_proxy.plan_aggregate(jsonb, jsonb, bigint);

-- The release removes an obsolete private interface or replaces its signature.
-- squawk-ignore ban-drop-function
DROP FUNCTION IF EXISTS data_proxy.divide_averages(text);

-- The release removes an obsolete private interface or replaces its signature.
-- squawk-ignore ban-drop-function
DROP FUNCTION IF EXISTS data_proxy.page_aggregate(
    text, text, bigint, bigint, bigint, bigint
);

-- The release removes an obsolete private interface or replaces its signature.
-- squawk-ignore ban-drop-function
DROP FUNCTION IF EXISTS data_proxy.meta_columns(jsonb, text);

-- The release removes an obsolete private interface or replaces its signature.
-- squawk-ignore ban-drop-function
DROP FUNCTION IF EXISTS data_proxy.agg(text, text);

-- The release removes an obsolete private interface or replaces its signature.
-- squawk-ignore ban-drop-function
DROP FUNCTION IF EXISTS data_proxy.hll(text, text, text, text, integer);

-- The release removes an obsolete private interface or replaces its signature.
-- squawk-ignore ban-drop-function
DROP FUNCTION IF EXISTS data_proxy.snapshot(text);

-- The release removes an obsolete private interface or replaces its signature.
-- squawk-ignore ban-drop-function
DROP FUNCTION IF EXISTS data_proxy.source_label(text[]);

-- The release removes an obsolete private interface or replaces its signature.
-- squawk-ignore ban-drop-function
DROP FUNCTION IF EXISTS data_proxy.set_response_headers(text, bigint);

-- +goose Down
SELECT 1;
