-- =============================================================================
-- rollout/drop-foreign-tables.sql: the rollback of the cutover, step 1 of 2.
--
-- Drops every foreign table of the pg_data_proxy wrapper in the selected schemas.
-- The caller passes the schemas as the psql variable :schemas (a text array).
-- The caller restores legacy objects after this script succeeds.
--
-- Rules of this step:
--   * It is atomic: one transaction, so a failure leaves every table in place.
--   * It uses plain DROP, never CASCADE. A dependent object must block the rollback
--     (SQLSTATE 2BP01) instead of disappearing.
--   * It selects by wrapper and schema, so foreign tables of other wrappers and of
--     other schemas stay.
-- =============================================================================
\if :{?expect_blocked_rollback}
\set ON_ERROR_STOP off
\else
\set ON_ERROR_STOP on
\endif

BEGIN;
SET LOCAL search_path = pg_catalog;

-- Generate one DROP FOREIGN TABLE statement per table, then run each with \gexec.
SELECT format('DROP FOREIGN TABLE %I.%I;', n.nspname, c.relname)
FROM pg_foreign_table AS f
INNER JOIN pg_class AS c ON f.ftrelid = c.oid
INNER JOIN pg_namespace AS n ON c.relnamespace = n.oid
INNER JOIN pg_foreign_server AS s ON f.ftserver = s.oid
INNER JOIN pg_foreign_data_wrapper AS w ON s.srvfdw = w.oid
WHERE n.nspname = ANY(:'schemas'::text[])
  AND w.fdwname = 'pg_data_proxy'
ORDER BY n.nspname, c.relname
\gexec

COMMIT;
