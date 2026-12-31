-- +goose Up
-- Group sync history, schedules and control RPCs in syncs.
CREATE SCHEMA syncs;

COMMENT ON SCHEMA syncs IS
'Sync history, schedules and control operations
The runs, the schedules, the logs, the queues and the errors of the sync. PostgREST serves it.';

-- +goose ENVSUB ON
GRANT USAGE ON SCHEMA syncs TO "${AUTH_USER_ROLE}";

ALTER DEFAULT PRIVILEGES FOR ROLE "${PGUSER}" IN SCHEMA syncs GRANT
SELECT
    ON TABLES TO "${AUTH_USER_ROLE}";

ALTER DEFAULT PRIVILEGES FOR ROLE "${PGUSER}" IN SCHEMA syncs
GRANT EXECUTE ON FUNCTIONS TO "${AUTH_USER_ROLE}";

-- +goose ENVSUB OFF

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER VIEW console.runs SET SCHEMA syncs;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER VIEW console.tasks SET SCHEMA syncs;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER VIEW console.steps SET SCHEMA syncs;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER VIEW console.logs SET SCHEMA syncs;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER VIEW console.queues SET SCHEMA syncs;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER VIEW console.errors SET SCHEMA syncs;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER VIEW console.schedules SET SCHEMA syncs;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER VIEW console.overview SET SCHEMA syncs;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION console.refuse_write() SET SCHEMA syncs;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION console.sync(text) SET SCHEMA syncs;

-- The same release updates callers while PostgreSQL preserves object identity.
-- squawk-ignore renaming-object
ALTER FUNCTION syncs.sync(text) RENAME TO run;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION console.sync(text, text, text[], text[]) SET SCHEMA syncs;

-- The same release updates callers while PostgreSQL preserves object identity.
-- squawk-ignore renaming-object
ALTER FUNCTION syncs.sync(text, text, text[], text[]) RENAME TO run;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION console.schedule(text) SET SCHEMA syncs;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION console.schedule(text, text, text) SET SCHEMA syncs;

-- A SQL function stores its body as text, so the two readers are redefined with the new names.
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION syncs.run(id text DEFAULT NULL)
    RETURNS SETOF syncs.runs
    LANGUAGE sql
    STABLE
    SET search_path = pg_catalog, pg_temp
    AS $$
    SELECT
        r.*
    FROM
        syncs.runs r
    WHERE
        $1 IS NULL
        OR r.id = $1
$$;

CREATE OR REPLACE FUNCTION syncs.schedule(name text DEFAULT NULL)
    RETURNS SETOF syncs.schedules
    LANGUAGE sql
    STABLE
    SET search_path = pg_catalog, pg_temp
    AS $$
    SELECT
        s.*
    FROM
        syncs.schedules s
    WHERE
        $1 IS NULL
        OR s.name = $1
$$;

-- +goose StatementEnd
-- The writing overloads call functions of data_proxy only. They keep their bodies, and a body names no moved object.
-- +goose Down

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION syncs.schedule(text, text, text) SET SCHEMA console;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION syncs.schedule(text) SET SCHEMA console;

-- The same release updates callers while PostgreSQL preserves object identity.
-- squawk-ignore renaming-object
ALTER FUNCTION syncs.run(text, text, text[], text[]) RENAME TO sync;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION syncs.sync(text, text, text[], text[]) SET SCHEMA console;

-- The same release updates callers while PostgreSQL preserves object identity.
-- squawk-ignore renaming-object
ALTER FUNCTION syncs.run(text) RENAME TO sync;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION syncs.sync(text) SET SCHEMA console;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION syncs.refuse_write() SET SCHEMA console;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER VIEW syncs.overview SET SCHEMA console;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER VIEW syncs.schedules SET SCHEMA console;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER VIEW syncs.errors SET SCHEMA console;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER VIEW syncs.queues SET SCHEMA console;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER VIEW syncs.logs SET SCHEMA console;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER VIEW syncs.steps SET SCHEMA console;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER VIEW syncs.tasks SET SCHEMA console;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER VIEW syncs.runs SET SCHEMA console;

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION console.sync(id text DEFAULT NULL)
    RETURNS SETOF console.runs
    LANGUAGE sql
    STABLE
    SET search_path = pg_catalog, pg_temp
    AS $$
    SELECT
        r.*
    FROM
        console.runs r
    WHERE
        $1 IS NULL
        OR r.id = $1
$$;

CREATE OR REPLACE FUNCTION console.schedule(name text DEFAULT NULL)
    RETURNS SETOF console.schedules
    LANGUAGE sql
    STABLE
    SET search_path = pg_catalog, pg_temp
    AS $$
    SELECT
        s.*
    FROM
        console.schedules s
    WHERE
        $1 IS NULL
        OR s.name = $1
$$;

-- +goose StatementEnd
-- +goose ENVSUB ON
ALTER DEFAULT PRIVILEGES FOR ROLE "${PGUSER}" IN SCHEMA syncs
REVOKE EXECUTE ON FUNCTIONS FROM "${AUTH_USER_ROLE}";

ALTER DEFAULT PRIVILEGES FOR ROLE "${PGUSER}" IN SCHEMA syncs REVOKE
SELECT
    ON TABLES FROM "${AUTH_USER_ROLE}";

-- +goose ENVSUB OFF

-- Rollback removes the schema after returning or removing its objects.
-- squawk-ignore ban-drop-schema
DROP SCHEMA syncs;
