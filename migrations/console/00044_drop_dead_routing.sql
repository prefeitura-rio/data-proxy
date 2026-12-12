-- +goose Up
-- squawk-ignore-file prefer-robust-stmts, ban-drop-default, ban-drop-column, ban-drop-function
-- The migration drops dead routing objects. meta.column_names replaces the jsonb column.
-- noqa: disable=LT01,LT05,LT14,CP03,AL05
-- Drop what no served object calls any more: covered_by_fallback, and the flags in meta.columns.
-- Only the change feed reads the columns of a table, and it needs the names. meta.column_names keeps them.
-- The sync writes meta at each run, so the new column fills at the next run. Until then the feed reads no column.

DROP FUNCTION IF EXISTS data_proxy.covered_by_fallback(text);

ALTER TABLE data_proxy.meta ADD COLUMN column_names text[] NOT NULL DEFAULT '{}';
UPDATE data_proxy.meta SET column_names = ARRAY(
    SELECT c ->> 'name' FROM jsonb_array_elements(columns) WITH ORDINALITY AS item(c, n) ORDER BY n
);
ALTER TABLE data_proxy.meta ALTER COLUMN column_names DROP DEFAULT;
ALTER TABLE data_proxy.meta DROP COLUMN columns;

COMMENT ON COLUMN data_proxy.meta.column_names IS 'The column names of the table, in order, for the change feed';

-- +goose Down
ALTER TABLE data_proxy.meta ADD COLUMN columns jsonb NOT NULL DEFAULT '[]';
UPDATE data_proxy.meta SET columns = coalesce((
    SELECT jsonb_agg(jsonb_build_object('name', c) ORDER BY n) FROM unnest(column_names) WITH ORDINALITY AS item(c, n)
), '[]');
ALTER TABLE data_proxy.meta ALTER COLUMN columns DROP DEFAULT;
ALTER TABLE data_proxy.meta DROP COLUMN column_names;
