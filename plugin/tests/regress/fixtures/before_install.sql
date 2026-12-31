-- Record application state at migration 37 so installation cannot hide grant changes.
DO $$ BEGIN
  IF (SELECT max(version_id) FROM public.goose_db_version WHERE is_applied)<>37 THEN
    RAISE EXCEPTION 'upgrade fixture must start at migration 37';
  END IF;
END $$;
CREATE SCHEMA plugin_install;
CREATE TABLE plugin_install.before_schema AS
SELECT oid,nspowner,nspacl FROM pg_namespace WHERE nspname='data_proxy';
CREATE TABLE plugin_install.marker(id integer PRIMARY KEY,description text NOT NULL);
INSERT INTO plugin_install.marker VALUES(1,'preserve this application row');
GRANT SELECT ON plugin_install.marker TO dp_policy;
