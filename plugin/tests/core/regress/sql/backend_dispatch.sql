\set ECHO none
\set ON_ERROR_STOP on
\pset format unaligned
\pset tuples_only on
\o /dev/null
SET client_min_messages = warning;

CREATE FUNCTION plugin_test.backend_scan(text, jsonb) RETURNS SETOF record
AS '$libdir/pg_data_proxy', 'pg_data_proxy_backend_scan_rows' LANGUAGE C STABLE;
REVOKE ALL ON FUNCTION plugin_test.backend_scan(text, jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION plugin_test.backend_scan(text, jsonb) TO "user";
CREATE TABLE plugin_test.backend_data(id bigint, label text);
INSERT INTO plugin_test.backend_data VALUES (1, 'one'), (2, 'two'), (3, 'three');
REVOKE ALL ON plugin_test.backend_data FROM PUBLIC, "user";
CREATE FUNCTION backends.dispatch_test(request jsonb) RETURNS SETOF record
LANGUAGE plpgsql STABLE SET search_path = pg_catalog, pg_temp AS $$
BEGIN
  IF request -> 'options' IS DISTINCT FROM '{"marker":"registry"}'::jsonb THEN
    RAISE EXCEPTION 'backend options did not come from registry';
  END IF;
  IF request ->> 'error' = 'yes' THEN RAISE EXCEPTION 'backend failure' USING ERRCODE = 'PT409'; END IF;
  RETURN QUERY SELECT id, label FROM plugin_test.backend_data
    WHERE request -> 'policy' = '{"all":true}'::jsonb ORDER BY id;
END $$;
CREATE FUNCTION backends.dispatch_wrong_shape(jsonb) RETURNS SETOF record
LANGUAGE plpgsql STABLE AS $$ BEGIN RETURN QUERY SELECT 'not bigint'::text, 1::bigint; END $$;
SELECT backends.register('dispatch_test', 'backends.dispatch_test(jsonb)', 1, '{}', '{"marker":"registry"}');
SELECT backends.register('dispatch_wrong_shape', 'backends.dispatch_wrong_shape(jsonb)', 1, '{}', '{}');

SET ROLE dp_api;
DO $$
DECLARE actual text;
BEGIN
  SELECT string_agg(id::text || ':' || label, ',' ORDER BY id) INTO actual
  FROM plugin_test.backend_scan('dispatch_test', '{"version":1,"policy":{"all":true},"options":{"marker":"forged"}}') t(id bigint, label text);
  IF actual IS DISTINCT FROM '1:one,2:two,3:three' THEN RAISE EXCEPTION 'SQL backend returned %', actual; END IF;
  IF current_user <> 'dp_api' THEN RAISE EXCEPTION 'caller not restored after SQL backend'; END IF;
  BEGIN
    PERFORM * FROM plugin_test.backend_data;
    RAISE EXCEPTION 'caller gained backend data access';
  EXCEPTION WHEN insufficient_privilege THEN NULL;
  END;
  IF EXISTS (SELECT FROM plugin_test.backend_scan('dispatch_test', '{"version":1,"policy":null,"error":"yes"}') t(id bigint, label text)) THEN
    RAISE EXCEPTION 'null policy invoked backend';
  END IF;
END $$;
\echo ok - SQL backend executes as the extension owner and restores the caller

DO $$
DECLARE command text; expected text; actual text;
BEGIN
  FOR command, expected IN SELECT * FROM (VALUES
    ($q$SELECT * FROM plugin_test.backend_scan('dispatch_test', '{"policy":{"all":true}}') t(id bigint,label text)$q$, '22023'),
    ($q$SELECT * FROM plugin_test.backend_scan('dispatch_test', '{"version":"1","policy":{"all":true}}') t(id bigint,label text)$q$, '22023'),
    ($q$SELECT * FROM plugin_test.backend_scan('dispatch_test', '{"version":1,"policy":true}') t(id bigint,label text)$q$, '22023'),
    ($q$SELECT * FROM plugin_test.backend_scan('dispatch_test', '{"version":2,"policy":{"all":true}}') t(id bigint,label text)$q$, '22023'),
    ($q$SELECT * FROM plugin_test.backend_scan('dispatch_test', '{"version":1.1,"policy":{"all":true}}') t(id bigint,label text)$q$, '22023'),
    ($q$SELECT * FROM plugin_test.backend_scan('missing', '{"version":1,"policy":{"all":true}}') t(id bigint,label text)$q$, '55000'),
    ($q$SELECT * FROM plugin_test.backend_scan('dispatch_wrong_shape', '{"version":1,"policy":{"all":true}}') t(id bigint,label text)$q$, '42804'),
    ($q$SELECT * FROM plugin_test.backend_scan('dispatch_test', '{"version":1,"policy":{"all":true},"error":"yes"}') t(id bigint,label text)$q$, 'PT409')
  ) cases(command, expected) LOOP
    actual := NULL;
    BEGIN EXECUTE command;
    EXCEPTION WHEN OTHERS THEN actual := SQLSTATE;
    END;
    IF actual IS DISTINCT FROM expected THEN RAISE EXCEPTION 'backend error: got %, expected % for %', actual, expected, command; END IF;
    IF current_user <> 'dp_api' THEN RAISE EXCEPTION 'caller not restored after error'; END IF;
  END LOOP;
END $$;
RESET ROLE;
UPDATE data_proxy.backends SET enabled = FALSE WHERE name = 'dispatch_test';
SET ROLE dp_api;
DO $$
DECLARE refused boolean := false;
BEGIN
  BEGIN
    PERFORM * FROM plugin_test.backend_scan('dispatch_test', '{"version":1,"policy":{"all":true}}') t(id bigint,label text);
  EXCEPTION WHEN object_not_in_prerequisite_state THEN refused := true;
  END;
  IF NOT refused OR current_user <> 'dp_api' THEN RAISE EXCEPTION 'disabled backend check failed'; END IF;
END $$;
RESET ROLE;
UPDATE data_proxy.backends SET enabled = TRUE WHERE name = 'dispatch_test';
ALTER FUNCTION backends.dispatch_test(jsonb) VOLATILE;
SET ROLE dp_api;
DO $$
DECLARE refused boolean := false;
BEGIN
  BEGIN
    PERFORM * FROM plugin_test.backend_scan('dispatch_test', '{"version":1,"policy":{"all":true}}') t(id bigint,label text);
  EXCEPTION WHEN object_not_in_prerequisite_state THEN refused := true;
  END;
  IF NOT refused OR current_user <> 'dp_api' THEN RAISE EXCEPTION 'changed handler contract was trusted'; END IF;
END $$;
RESET ROLE;
ALTER FUNCTION backends.dispatch_test(jsonb) STABLE;
\echo ok - dispatch refuses unknown protocols, unavailable backends and wrong row shapes without changing the caller

SELECT backends.unregister('dispatch_test');
SELECT backends.unregister('dispatch_wrong_shape');
DROP FUNCTION backends.dispatch_test(jsonb), backends.dispatch_wrong_shape(jsonb);
DROP TABLE plugin_test.backend_data;
DROP FUNCTION plugin_test.backend_scan(text, jsonb);
\o
SELECT 'pg_data_proxy SQL backend dispatch passed';
