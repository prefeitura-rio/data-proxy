-- +goose Up
-- squawk-ignore-file ban-set-schema, renaming-object, ban-drop-schema
-- Section 14 of refactor.txt: the sync runs, the queues, the logs, the errors and the schedules leave the console schema
-- for a schema of their own. A view keeps its text, grants and identity when it moves, and a function that returns
-- the row type of a view follows it. console.sync becomes syncs.run, and console.schedule becomes syncs.schedule.
-- health, synced, files and permissions stay in console until the schemas api and config take them.
-- The console UI, the k6 scenarios and the docs call the new names in the same release.

CREATE SCHEMA syncs;
COMMENT ON SCHEMA syncs IS 'The runs, the schedules, the logs, the queues and the errors of the sync. PostgREST serves it.';

-- +goose ENVSUB ON
GRANT USAGE ON SCHEMA syncs TO "${AUTH_USER_ROLE}";

ALTER DEFAULT PRIVILEGES FOR ROLE "${PGUSER}" IN SCHEMA syncs
GRANT SELECT ON TABLES TO "${AUTH_USER_ROLE}";

ALTER DEFAULT PRIVILEGES FOR ROLE "${PGUSER}" IN SCHEMA syncs
GRANT EXECUTE ON FUNCTIONS TO "${AUTH_USER_ROLE}";
-- +goose ENVSUB OFF

ALTER VIEW console.runs SET SCHEMA syncs;
ALTER VIEW console.tasks SET SCHEMA syncs;
ALTER VIEW console.steps SET SCHEMA syncs;
ALTER VIEW console.logs SET SCHEMA syncs;
ALTER VIEW console.queues SET SCHEMA syncs;
ALTER VIEW console.errors SET SCHEMA syncs;
ALTER VIEW console.schedules SET SCHEMA syncs;
ALTER VIEW console.overview SET SCHEMA syncs;
ALTER FUNCTION console.refuse_write() SET SCHEMA syncs;

ALTER FUNCTION console.sync(text) SET SCHEMA syncs;
ALTER FUNCTION syncs.sync(text) RENAME TO run;
ALTER FUNCTION console.sync(text, text, text[], text[]) SET SCHEMA syncs;
ALTER FUNCTION syncs.sync(text, text, text[], text[]) RENAME TO run;
ALTER FUNCTION console.schedule(text) SET SCHEMA syncs;
ALTER FUNCTION console.schedule(text, text, text) SET SCHEMA syncs;

-- A SQL function stores its body as text, so the two readers are redefined with the new names.
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION syncs.run(id text DEFAULT NULL)
RETURNS SETOF syncs.runs
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp AS $$
    SELECT r.* FROM syncs.runs r WHERE $1 IS NULL OR r.id = $1
$$;

CREATE OR REPLACE FUNCTION syncs.schedule(name text DEFAULT NULL)
RETURNS SETOF syncs.schedules
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp AS $$
    SELECT s.* FROM syncs.schedules s WHERE $1 IS NULL OR s.name = $1
$$;
-- +goose StatementEnd

-- The writing overloads call functions of data_proxy only. They keep their bodies, and a body names no moved object.

-- +goose Down
ALTER FUNCTION syncs.schedule(text, text, text) SET SCHEMA console;
ALTER FUNCTION syncs.schedule(text) SET SCHEMA console;
ALTER FUNCTION syncs.run(text, text, text[], text[]) RENAME TO sync;
ALTER FUNCTION syncs.sync(text, text, text[], text[]) SET SCHEMA console;
ALTER FUNCTION syncs.run(text) RENAME TO sync;
ALTER FUNCTION syncs.sync(text) SET SCHEMA console;

ALTER FUNCTION syncs.refuse_write() SET SCHEMA console;
ALTER VIEW syncs.overview SET SCHEMA console;
ALTER VIEW syncs.schedules SET SCHEMA console;
ALTER VIEW syncs.errors SET SCHEMA console;
ALTER VIEW syncs.queues SET SCHEMA console;
ALTER VIEW syncs.logs SET SCHEMA console;
ALTER VIEW syncs.steps SET SCHEMA console;
ALTER VIEW syncs.tasks SET SCHEMA console;
ALTER VIEW syncs.runs SET SCHEMA console;

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION console.sync(id text DEFAULT NULL)
RETURNS SETOF console.runs
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp AS $$
    SELECT r.* FROM console.runs r WHERE $1 IS NULL OR r.id = $1
$$;

CREATE OR REPLACE FUNCTION console.schedule(name text DEFAULT NULL)
RETURNS SETOF console.schedules
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp AS $$
    SELECT s.* FROM console.schedules s WHERE $1 IS NULL OR s.name = $1
$$;
-- +goose StatementEnd

-- +goose ENVSUB ON
ALTER DEFAULT PRIVILEGES FOR ROLE "${PGUSER}" IN SCHEMA syncs
REVOKE EXECUTE ON FUNCTIONS FROM "${AUTH_USER_ROLE}";

ALTER DEFAULT PRIVILEGES FOR ROLE "${PGUSER}" IN SCHEMA syncs
REVOKE SELECT ON TABLES FROM "${AUTH_USER_ROLE}";
-- +goose ENVSUB OFF

DROP SCHEMA syncs;
