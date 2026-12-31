-- +goose Up
-- Replace obsolete column metadata with ordered change-feed column names.

-- The release removes an obsolete private interface or replaces its signature.
-- squawk-ignore ban-drop-function
DROP FUNCTION IF EXISTS data_proxy.covered_by_fallback(text);

ALTER TABLE data_proxy.meta
    -- Goose rolls back the entire migration if this statement fails.
    -- squawk-ignore prefer-robust-stmts
    ADD COLUMN column_names text[] NOT NULL DEFAULT '{}';

UPDATE
    data_proxy.meta AS metadata
SET
    column_names = ARRAY(
        SELECT source_column.definition ->> 'name'
        FROM JSONB_ARRAY_ELEMENTS(metadata.columns)
        WITH ORDINALITY AS source_column (definition, position)
        ORDER BY source_column.position
    );

ALTER TABLE data_proxy.meta
    -- Publishers supply this value after the transition or rollback.
    -- squawk-ignore ban-drop-default,prefer-robust-stmts
    ALTER COLUMN column_names DROP DEFAULT;

ALTER TABLE data_proxy.meta
    -- The hard cut converts this metadata before removing its old representation.
    -- squawk-ignore ban-drop-column,prefer-robust-stmts
    DROP COLUMN columns;

COMMENT ON COLUMN data_proxy.meta.column_names IS
'Ordered column names for the change feed
The column names of the table, in order, for the change feed';

-- +goose Down
ALTER TABLE data_proxy.meta
    -- Goose rolls back the entire migration if this statement fails.
    -- squawk-ignore prefer-robust-stmts
    ADD COLUMN columns jsonb NOT NULL DEFAULT '[]';

UPDATE
    data_proxy.meta AS metadata
SET
    columns = COALESCE((
        SELECT JSONB_AGG(
            JSONB_BUILD_OBJECT('name', source_column.name)
            ORDER BY source_column.position
        )
        FROM UNNEST(metadata.column_names)
        WITH ORDINALITY AS source_column (name, position)
    ), '[]');

ALTER TABLE data_proxy.meta
    -- Publishers supply this value after the transition or rollback.
    -- squawk-ignore ban-drop-default,prefer-robust-stmts
    ALTER COLUMN columns DROP DEFAULT;

COMMENT ON COLUMN data_proxy.meta.columns IS
'Legacy serving column metadata';

ALTER TABLE data_proxy.meta
    -- The hard cut converts this metadata before removing its old representation.
    -- squawk-ignore ban-drop-column,prefer-robust-stmts
    DROP COLUMN column_names;
