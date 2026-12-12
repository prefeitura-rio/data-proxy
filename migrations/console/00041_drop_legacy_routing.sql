-- +goose Up
-- squawk-ignore-file ban-drop-function
-- Each dropped function served only the legacy routing views that this release removes. No served object calls it.
-- noqa: disable=LT05
-- Drop the routing functions that no served object calls: the filter header parser, the aggregate planner,
-- agg, hll, and the snapshot and column helpers that only they used.
-- The sync installs the routing functions at each run, so a database that the sync reached after this
-- migration never gets them back. Down is empty for the same reason: the older sync recreates them.
DROP FUNCTION IF EXISTS data_proxy.request_filter();
DROP FUNCTION IF EXISTS data_proxy.render_comparison(jsonb, text[]);
DROP FUNCTION IF EXISTS data_proxy.render_group(jsonb, text[]);
DROP FUNCTION IF EXISTS data_proxy.render_filter_node(jsonb, text[]);
DROP FUNCTION IF EXISTS data_proxy.render_dl_where(jsonb, text[]);
DROP FUNCTION IF EXISTS data_proxy.render_dl_columns(jsonb, text[]);
DROP FUNCTION IF EXISTS data_proxy.render_dl_tail(jsonb, text[]);
DROP FUNCTION IF EXISTS data_proxy.project_columns(text[], text[]);
DROP FUNCTION IF EXISTS data_proxy.plan_aggregate_group(jsonb, jsonb);
DROP FUNCTION IF EXISTS data_proxy.plan_aggregate_duckdb_order(jsonb, jsonb);
DROP FUNCTION IF EXISTS data_proxy.plan_aggregate_tail(jsonb, jsonb, bigint, bigint);
DROP FUNCTION IF EXISTS data_proxy.plan_aggregate_order(jsonb, jsonb);
DROP FUNCTION IF EXISTS data_proxy.plan_aggregate_items(jsonb, jsonb);
DROP FUNCTION IF EXISTS data_proxy.plan_aggregate(jsonb, jsonb, bigint);
DROP FUNCTION IF EXISTS data_proxy.divide_averages(text);
DROP FUNCTION IF EXISTS data_proxy.page_aggregate(text, text, bigint, bigint, bigint, bigint);
DROP FUNCTION IF EXISTS data_proxy.meta_columns(jsonb, text);
DROP FUNCTION IF EXISTS data_proxy.agg(text, text);
DROP FUNCTION IF EXISTS data_proxy.hll(text, text, text, text, integer);
DROP FUNCTION IF EXISTS data_proxy.snapshot(text);
DROP FUNCTION IF EXISTS data_proxy.source_label(text[]);
DROP FUNCTION IF EXISTS data_proxy.set_response_headers(text, bigint);

-- +goose Down
SELECT 1;
