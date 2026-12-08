\set ON_ERROR_STOP on
-- Rollback is atomic. Dependencies must block it rather than disappear through CASCADE.
BEGIN;
SET LOCAL search_path = pg_catalog;
SELECT format('DROP FOREIGN TABLE %I.%I;',n.nspname,c.relname)
FROM pg_foreign_table AS f
INNER JOIN pg_class AS c ON f.ftrelid=c.oid
INNER JOIN pg_namespace AS n ON c.relnamespace=n.oid
INNER JOIN pg_foreign_server AS s ON f.ftserver=s.oid
INNER JOIN pg_foreign_data_wrapper AS w ON s.srvfdw=w.oid
WHERE n.nspname = ANY(:'schemas'::text[]) AND w.fdwname='pg_data_proxy'
ORDER BY n.nspname,c.relname
\gexec
COMMIT;
