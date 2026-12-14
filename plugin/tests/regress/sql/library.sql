\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages = warning;

CREATE FUNCTION plugin_test.library_scan(text, jsonb) RETURNS SETOF record
AS '$libdir/pg_data_proxy', 'pg_data_proxy_backend_scan_rows' LANGUAGE c STABLE;
REVOKE ALL ON FUNCTION plugin_test.library_scan(text, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION plugin_test.library_scan(text, jsonb) TO "user";
CREATE FUNCTION plugin_test.library_mode(text) RETURNS void
AS '/tmp/pg_data_proxy_test_backend', 'pg_data_proxy_test_mode' LANGUAGE c STRICT;
REVOKE ALL ON FUNCTION plugin_test.library_mode(text) FROM PUBLIC;
CREATE FUNCTION backends.library_test(jsonb) RETURNS SETOF record
AS '/tmp/pg_data_proxy_test_backend', 'pg_data_proxy_test_handler' LANGUAGE c STABLE;

CREATE TABLE plugin_test.library_data(id bigint, label text);
INSERT INTO plugin_test.library_data VALUES (1, 'one'), (2, 'two'), (3, 'three');
REVOKE ALL ON plugin_test.library_data FROM PUBLIC, "user";
CREATE FUNCTION plugin_test.library_reference(request jsonb) RETURNS TABLE(id bigint, label text)
LANGUAGE sql STABLE AS $$
  SELECT id, label FROM plugin_test.library_data
  WHERE request -> 'policy' = '{"all":true}'::jsonb ORDER BY id
$$;
REVOKE ALL ON FUNCTION plugin_test.library_reference(jsonb) FROM PUBLIC;
SELECT backends.register('testlib', 'backends.library_test(jsonb)', 1, '{}', '{}');

SET ROLE dp_api;
DO $$
DECLARE result text;
BEGIN
  SELECT string_agg(id::text || ':' || label, ',' ORDER BY id) INTO result
  FROM plugin_test.library_scan('testlib', '{"version":1,"policy":{"all":true}}') t(id bigint, label text);
  IF result IS DISTINCT FROM '1:one,2:two,3:three' THEN RAISE EXCEPTION 'library returned %', result; END IF;
  IF current_user <> 'dp_api' THEN RAISE EXCEPTION 'library retained owner privileges'; END IF;
  BEGIN
    PERFORM * FROM plugin_test.library_data;
    RAISE EXCEPTION 'library leaked data privileges';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
END $$;
RESET ROLE;
\echo ok - the library entry point returns typed rows as the extension owner and restores the caller

DO $$
DECLARE mode text; expected text; actual text;
BEGIN
  FOR mode, expected IN SELECT * FROM (VALUES
    ('version', '22023'), ('size', '22023'), ('callback', '22023'), ('null_api', '22023'),
    ('null_result', '42804'), ('no_rows', '42804'), ('name', '42804'),
    ('type', '42804'), ('count', '42804'), ('error', 'HV000')
  ) cases(mode, expected) LOOP
    PERFORM plugin_test.library_mode(mode);
    EXECUTE 'SET LOCAL ROLE dp_api';
    actual := NULL;
    BEGIN
      PERFORM * FROM plugin_test.library_scan('testlib', '{"version":1,"policy":{"all":true}}') t(id bigint, label text);
    EXCEPTION WHEN OTHERS THEN actual := SQLSTATE;
    END;
    IF actual IS DISTINCT FROM expected OR current_user <> 'dp_api' THEN
      RAISE EXCEPTION 'library mode %: got %, expected %, caller %', mode, actual, expected, current_user;
    END IF;
    EXECUTE 'RESET ROLE';
  END LOOP;
END $$;
SELECT plugin_test.library_mode('normal');
\echo ok - the core refuses incompatible library APIs and wrong row shapes and preserves backend errors

SELECT plugin_test.library_mode('error');
SET ROLE dp_api;
DO $$ BEGIN
  IF EXISTS (SELECT FROM plugin_test.library_scan('testlib', '{"version":1,"policy":null}') t(id bigint,label text)) THEN
    RAISE EXCEPTION 'NULL policy invoked library';
  END IF;
END $$;
RESET ROLE;
SELECT plugin_test.library_mode('normal');
SELECT backends.unregister('testlib');
DROP FUNCTION backends.library_test(jsonb);
DROP FUNCTION plugin_test.library_mode(text), plugin_test.library_scan(text,jsonb), plugin_test.library_reference(jsonb);
DROP TABLE plugin_test.library_data;
\echo ok - NULL policy never invokes the library callback
\o
SELECT 'pg_data_proxy library backend passed';
