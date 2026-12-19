-- Compare a DuckLake foreign table with a native twin under the same subjects.
-- The production access function and PostgREST request hook remain unchanged.
SELECT plugin_test.publish('http_rows');
CREATE TABLE default__plugin.http_reference AS SELECT * FROM plugin_test.reference;
-- Mirror DuckLake's DECIMAL(18,2), including the scale of zero in text output.
ALTER TABLE default__plugin.http_reference ALTER COLUMN amount TYPE numeric(18,2);
COMMENT ON TABLE default__plugin.http_reference IS 'Native reference rows for DuckDB HTTP tests';
ALTER TABLE default__plugin.http_reference ENABLE ROW LEVEL SECURITY;
CREATE POLICY visible_rows ON default__plugin.http_reference USING (
    current_setting('app.claim_sub', true) = 'all'
    OR (current_setting('app.claim_sub', true) = 'restricted' AND id = 1)
);
COMMENT ON POLICY visible_rows ON default__plugin.http_reference IS 'Limit native reference rows by fixture subject';
GRANT SELECT ON default__plugin.http_reference TO "user";
