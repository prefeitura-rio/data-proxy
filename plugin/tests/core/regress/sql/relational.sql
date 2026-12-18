\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages = warning;
\getenv core_fixtures PLUGIN_CORE_FIXTURES
\ir :core_fixtures/differential.sql
SELECT cases.same('window frames and NULL groups', 'SELECT id, sum(value) OVER (PARTITION BY k ORDER BY id ROWS BETWEEN 1 PRECEDING AND 1 FOLLOWING) FROM :rows');
SELECT cases.same('ranks and navigation', 'SELECT id, rank() OVER (ORDER BY value NULLS FIRST), lag(label) OVER (ORDER BY id) FROM :rows');
SELECT cases.same('materialized CTE reused', 'WITH r AS MATERIALIZED (SELECT * FROM :rows) SELECT a.id, b.value FROM r a JOIN r b USING (k)');
SELECT cases.same('inlined CTE', 'WITH r AS NOT MATERIALIZED (SELECT * FROM :rows) SELECT id FROM r WHERE k IS NOT TRUE');
SELECT cases.same('recursive CTE', 'WITH RECURSIVE r(id) AS (SELECT id FROM :rows WHERE id = 1 UNION ALL SELECT t.id FROM :rows t JOIN r ON t.id = r.id + 1) SELECT * FROM r');
SELECT cases.same('UNION deduplicates NULLs', 'SELECT id FROM :rows UNION SELECT id FROM :rows');
SELECT cases.same('INTERSECT ALL preserves multiplicity', 'SELECT k FROM :rows INTERSECT ALL SELECT k FROM :rows');
SELECT cases.same('EXCEPT handles NULLs', 'SELECT id FROM :rows EXCEPT SELECT id FROM :rows WHERE k');
SELECT cases.same('correlated LATERAL', 'SELECT r.id, q.n FROM :rows r CROSS JOIN LATERAL (SELECT count(*) n FROM :rows s WHERE s.id <= r.id) q');
SELECT cases.same('semi and anti joins', 'SELECT id FROM :rows r WHERE EXISTS (SELECT FROM :rows s WHERE s.k = r.k AND s.id <> r.id) AND NOT EXISTS (SELECT FROM :rows z WHERE z.id = r.id + 10)');
SELECT cases.same('full outer join', 'SELECT a.id a, b.id b FROM :rows a FULL JOIN :rows b ON a.id = b.id + 1');
SELECT cases.same('distinct on with NULL order', 'SELECT DISTINCT ON (k) k, id FROM :rows ORDER BY k NULLS FIRST, id DESC');
CREATE TABLE cases.parent (LIKE cases.reference);
ALTER FOREIGN TABLE cases.rows INHERIT cases.parent;
SELECT cases.same('inheritance scan', 'SELECT id, value FROM :rows');
DO $$ BEGIN
  IF (SELECT count(*) FROM cases.parent) <> (SELECT count(*) FROM cases.reference)
    OR EXISTS (SELECT FROM ONLY cases.parent) THEN RAISE EXCEPTION 'inheritance lost rows or ONLY included child'; END IF;
END $$;
\o
\echo ok - windows, CTEs, set operations, lateral joins and inheritance equal native rows
\o /dev/null
DROP SCHEMA cases CASCADE;
DROP FUNCTION backends.cases(jsonb);
DROP SERVER cases;
DROP EXTENSION pg_data_proxy CASCADE;
