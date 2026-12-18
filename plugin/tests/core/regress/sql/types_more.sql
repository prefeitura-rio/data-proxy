\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages = warning;
\getenv core_fixtures PLUGIN_CORE_FIXTURES
\ir :core_fixtures/differential.sql
SELECT cases.same('all types including TOAST and NULLs', 'SELECT * FROM :rows');
SELECT cases.same('range containment and overlap', 'SELECT id, isempty(span), lower(span), upper(span) FROM :rows WHERE span && int8range(2,8) OR span IS NULL');
SELECT cases.same('inet and cidr operators', 'SELECT id, host(address), masklen(network) FROM :rows WHERE address <<= network');
SELECT cases.same('enum and domain', 'SELECT id, mood, positive + 1 FROM :rows WHERE mood >= ''quiet'' AND positive > 1');
SELECT cases.same('interval arithmetic', 'SELECT id, timestamp ''2024-02-28'' + duration FROM :rows');
SELECT cases.same('array dimensions, NULL elements and empty arrays', 'SELECT id, items, array_dims(items), cardinality(items), items[1] FROM :rows');
SELECT cases.same('TOAST text, UTF8 and NULLs', 'SELECT id, length(label), octet_length(label), left(label,3) FROM :rows');
SELECT cases.same('text output and type identity', 'SELECT pg_typeof(span)::text, pg_typeof(address)::text, pg_typeof(mood)::text, pg_typeof(positive)::text, items::text FROM :rows');
\o
\echo ok - ranges, networks, enum, domain, interval, arrays and toasted UTF8 equal native values
\o /dev/null
DROP SCHEMA cases CASCADE;
DROP FUNCTION backends.cases(jsonb);
DROP SERVER cases;
DROP EXTENSION pg_data_proxy CASCADE;
