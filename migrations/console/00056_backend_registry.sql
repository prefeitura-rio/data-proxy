-- +goose Up
-- Register owner-controlled backend handlers and their capabilities.
-- Invalidate plans when registry entries or handler dependencies change.
CREATE SCHEMA backends;

COMMENT ON SCHEMA backends IS
'Private backend handlers and registration operations
Private backend handlers and their registration API. PostgREST does not serve this schema. Extension-owned helper names use the extension__object convention.';

-- Goose rolls back the entire migration if this statement fails.
-- squawk-ignore prefer-robust-stmts
CREATE TABLE data_proxy.backends (
    name text PRIMARY KEY CHECK (
        name ~ '^[a-z][a-z0-9_]{0,29}$'
        AND name !~ '__'
        AND name NOT IN ('register', 'unregister')
    ),
    handler regprocedure NOT NULL,
    -- Protocol versions and partition windows retain their integer API types.
    -- squawk-ignore prefer-bigint-over-int
    protocol integer NOT NULL CHECK (protocol = 1),
    capabilities jsonb NOT NULL CHECK (jsonb_typeof(capabilities) = 'object'),
    enabled boolean NOT NULL DEFAULT TRUE,
    options jsonb NOT NULL CHECK (jsonb_typeof(options) = 'object')
);

COMMENT ON TABLE data_proxy.backends IS
'Trusted backend handlers, their protocol version, declared capabilities and
owner-supplied options.';

COMMENT ON COLUMN data_proxy.backends.handler IS
'Required SQL handler identity
C-language handlers identify a library backend.';

-- +goose StatementBegin
CREATE FUNCTION backends.valid_capabilities(document jsonb)
    RETURNS boolean
    LANGUAGE plpgsql
    IMMUTABLE
    SET search_path = pg_catalog, pg_temp
    AS $$
DECLARE
    category record;
    kind record;
    item jsonb;
BEGIN
    IF jsonb_typeof(document) IS DISTINCT FROM 'object' THEN
        RETURN FALSE;
    END IF;
    FOR category IN
    SELECT
        *
    FROM
        jsonb_each(document)
        LOOP
            CASE category.key
            WHEN 'limit' THEN
                IF jsonb_typeof(category.value) <> 'boolean' THEN
                        RETURN FALSE;
                    END IF;
            WHEN 'aggregates' THEN
                IF jsonb_typeof(category.value) <> 'array' THEN
                    RETURN FALSE;
                END IF;
            FOR item IN
            SELECT
                *
            FROM
                jsonb_array_elements(category.value)
                LOOP
                    IF jsonb_typeof(item) <> 'string' OR item #>> '{}' !~ '^[a-z][a-z0-9_]*$' THEN
                        RETURN FALSE;
                    END IF;
                END LOOP;
            WHEN 'source_types' THEN
                IF jsonb_typeof(category.value) <> 'object' THEN
                    RETURN FALSE;
                END IF;
            FOR kind IN
            SELECT
                *
            FROM
                jsonb_each(category.value)
                LOOP
                    IF kind.key NOT IN ('bigint', 'boolean', 'uuid', 'date', 'timestamp', 'timestamptz', 'text', 'numeric') OR jsonb_typeof(kind.value) <> 'array' THEN
                        RETURN FALSE;
                    END IF;
                    FOR item IN
                    SELECT
                        *
                    FROM
                        jsonb_array_elements(kind.value)
                        LOOP
                            IF jsonb_typeof(item) <> 'string' OR item #>> '{}' = '' THEN
                                RETURN FALSE;
                            END IF;
                            IF item #>> '{}' ~ '[{}]' AND (kind.key <> 'numeric' OR length(item #>> '{}') - length(replace(item #>> '{}', '{p}', '')) <> 3 OR length(item #>> '{}') - length(replace(item #>> '{}', '{s}', '')) <> 3 OR replace(replace(item #>> '{}', '{p}', ''),'{s}','') ~ '[{}]') THEN
                                RETURN FALSE;
                            END IF;
                        END LOOP;
                END LOOP;
            WHEN 'predicates',
                'order' THEN
                IF jsonb_typeof(category.value) <> 'object' THEN
                    RETURN FALSE;
                END IF;
            FOR kind IN
            SELECT
                *
            FROM
                jsonb_each(category.value)
                LOOP
                    IF kind.key NOT IN ('bigint', 'boolean', 'uuid', 'date', 'timestamp', 'timestamptz', 'text', 'numeric') OR jsonb_typeof(kind.value) <> 'array' THEN
                        RETURN FALSE;
                    END IF;
                    FOR item IN
                    SELECT
                        *
                    FROM
                        jsonb_array_elements(kind.value)
                        LOOP
                            IF jsonb_typeof(item) <> 'string' THEN
                                RETURN FALSE;
                            END IF;
                            IF category.key = 'order' THEN
                                IF item #>> '{}' NOT IN ('C', 'POSIX') THEN
                                    RETURN FALSE;
                                END IF;
                            ELSIF item #>> '{}' NOT IN ('eq', 'neq', 'lt', 'lte', 'gt', 'gte', 'eq_any', 'neq_all', 'distinct', 'is_null', 'is_not_null', 'like', 'ilike', 'is_true', 'is_false', 'is_unknown') THEN
                                RETURN FALSE;
                            END IF;
                        END LOOP;
                END LOOP;
        ELSE
            RETURN FALSE;
            END CASE;
        END LOOP;
    RETURN TRUE;
END
$$;

-- +goose StatementEnd
COMMENT ON FUNCTION backends.valid_capabilities(jsonb) IS
'Validate declared exact backend operations
Validate the closed backend capability vocabulary. Missing capabilities keep work in PostgreSQL.';

ALTER TABLE data_proxy.backends
    -- Configuration tables are small and require immediate validation.
    -- squawk-ignore constraint-missing-not-valid,prefer-robust-stmts
    ADD CONSTRAINT backend_capabilities_valid CHECK (
        backends.valid_capabilities(capabilities)
    );

-- +goose StatementBegin
CREATE FUNCTION backends.register(
    name text, handler regprocedure, protocol integer, capabilities jsonb, options jsonb
)
    RETURNS void
    LANGUAGE plpgsql
    SET search_path = pg_catalog, pg_temp
    AS $$
DECLARE
    implementation pg_proc;
    extension_owner oid;
BEGIN
    SELECT
        extowner
    INTO
        STRICT extension_owner
    FROM
        pg_extension
    WHERE
        extname = 'pg_data_proxy';
    SELECT
        *
    INTO
        implementation
    FROM
        pg_proc
    WHERE
        oid = handler;
    IF name IS NULL OR name !~ '^[a-z][a-z0-9_]{0,29}$' OR name ~ '__' OR name IN ('register', 'unregister') OR protocol IS DISTINCT FROM 1 OR NOT backends.valid_capabilities(capabilities) OR jsonb_typeof(options) IS DISTINCT FROM 'object' OR implementation.oid IS NULL OR implementation.pronamespace <> 'backends'::regnamespace OR implementation.proowner <> extension_owner OR implementation.prokind <> 'f' OR implementation.provolatile <> 's' OR implementation.pronargs <> 1 OR implementation.proargtypes[0] <> 'jsonb'::regtype OR NOT implementation.proretset OR implementation.prorettype <> 'record'::regtype THEN
        RAISE EXCEPTION 'Invalid backend registration'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    INSERT INTO data_proxy.backends AS registered(name, handler, protocol, capabilities, options)
        VALUES (register.name, register.handler, register.protocol, register.capabilities, register.options)
    ON CONFLICT ON CONSTRAINT backends_pkey
        DO UPDATE SET
            handler = EXCLUDED.handler,
            protocol = EXCLUDED.protocol,
            capabilities = EXCLUDED.capabilities,
            options = EXCLUDED.options;
END
$$;

-- +goose StatementEnd
COMMENT ON FUNCTION backends.register(text, regprocedure, integer, jsonb, jsonb) IS
'Register a stable owner-controlled backend handler
Re-registration updates
capabilities and options without enabling a disabled backend.';

-- +goose StatementBegin
CREATE FUNCTION backends.unregister(name text)
    RETURNS void
    LANGUAGE plpgsql
    SET search_path = pg_catalog, pg_temp
    AS $$
BEGIN
    -- Lock the registry row against concurrent updates while checking foreign-table references.
    PERFORM
        1
    FROM
        data_proxy.backends AS registered
    WHERE
        registered.name = unregister.name
    FOR UPDATE;
    IF EXISTS(
        SELECT
        FROM
            pg_foreign_table AS t
        CROSS JOIN LATERAL pg_options_to_table(t.ftoptions) AS option
        CROSS JOIN LATERAL regexp_split_to_table(option.option_value, ',') AS entry(value)
    WHERE
        option.option_name = 'backends'
        AND split_part(entry.value, ':', 1) = unregister.name) THEN
RAISE EXCEPTION 'Backend % still serves a foreign table', name
        USING ERRCODE = 'dependent_objects_still_exist';
END IF;
    DELETE FROM data_proxy.backends AS registered
    WHERE registered.name = unregister.name;
END
$$;

-- +goose StatementEnd
COMMENT ON FUNCTION backends.unregister(text) IS
'Remove an unused backend registration
Remove an unused backend. A foreign table that names the backend prevents removal.';

CREATE FUNCTION data_proxy.invalidate_backends()
    RETURNS trigger
    AS '$libdir/pg_data_proxy', 'pg_data_proxy_invalidate_backends'
    LANGUAGE c;

COMMENT ON FUNCTION data_proxy.invalidate_backends() IS
'Invalidate pg_data_proxy foreign-table relcache entries after a backend registry
write.';

CREATE TRIGGER invalidate_backends
    AFTER INSERT OR UPDATE OR DELETE ON data_proxy.backends
    FOR EACH STATEMENT
    EXECUTE FUNCTION data_proxy.invalidate_backends();

COMMENT ON TRIGGER invalidate_backends ON data_proxy.backends IS
'Invalidate serving plans after backend registry changes';

REVOKE ALL ON ALL FUNCTIONS IN SCHEMA backends FROM public;

REVOKE ALL ON FUNCTION data_proxy.invalidate_backends() FROM public;

-- A registry row cannot own a pg_depend entry for a function OID. Remove it when its handler drops.
-- +goose StatementBegin
CREATE FUNCTION backends.handler_dropped()
    RETURNS event_trigger
    LANGUAGE plpgsql
    SET search_path = pg_catalog, pg_temp
    AS $$
DECLARE
    item record;
BEGIN
    FOR item IN SELECT DISTINCT
        b.name
    FROM
        data_proxy.backends b
        JOIN pg_event_trigger_dropped_objects() d ON d.classid = 'pg_proc'::regclass
        AND d.objid = b.handler::oid LOOP
            PERFORM
                backends.unregister(item.name);
        END LOOP;
END
$$;

-- +goose StatementEnd
COMMENT ON FUNCTION backends.handler_dropped() IS
'Remove registrations after their handler drops
Remove dropped handler registrations through the same foreign-table dependency guard as explicit unregister.';

REVOKE ALL ON FUNCTION backends.handler_dropped() FROM public;

-- SQLFluff lacks event-trigger DDL. PostgreSQL executes these constants in Goose's transaction.
-- +goose StatementBegin
DO $$
BEGIN
    EXECUTE 'CREATE EVENT TRIGGER data_proxy_handler_dropped ON sql_drop EXECUTE FUNCTION backends.handler_dropped()';
    EXECUTE 'COMMENT ON EVENT TRIGGER data_proxy_handler_dropped IS ''Remove registrations after their handler drops''';
END
$$;

-- +goose StatementEnd
COMMENT ON COLUMN data_proxy.backends.name IS
'Backend registry name without a double underscore';

COMMENT ON COLUMN data_proxy.backends.protocol IS
'Request protocol version supported by the handler';

COMMENT ON COLUMN data_proxy.backends.capabilities IS
'Declared exact operations and source representations';

COMMENT ON COLUMN data_proxy.backends.enabled IS
'Allow dispatch to this backend';

COMMENT ON COLUMN data_proxy.backends.options IS
'Owner-controlled backend options copied into each request';

-- +goose Down
-- +goose StatementBegin
DO $$
BEGIN
    EXECUTE 'DROP EVENT TRIGGER data_proxy_handler_dropped';
END
$$;

-- +goose StatementEnd

-- Rollback removes a branch-owned function or restores its previous name.
-- squawk-ignore ban-drop-function
DROP FUNCTION backends.handler_dropped();

DROP TRIGGER invalidate_backends ON data_proxy.backends;

-- Rollback removes a branch-owned function or restores its previous name.
-- squawk-ignore ban-drop-function
DROP FUNCTION data_proxy.invalidate_backends();

-- Goose rolls back the entire migration if this statement fails.
-- squawk-ignore prefer-robust-stmts
DROP TABLE data_proxy.backends;

-- Rollback removes a branch-owned function or restores its previous name.
-- squawk-ignore ban-drop-function
DROP FUNCTION backends.register(text, regprocedure, integer, jsonb, jsonb);

-- Rollback removes a branch-owned function or restores its previous name.
-- squawk-ignore ban-drop-function
DROP FUNCTION backends.unregister(text);

-- Rollback removes a branch-owned function or restores its previous name.
-- squawk-ignore ban-drop-function
DROP FUNCTION backends.valid_capabilities(jsonb);

-- Rollback removes the schema after returning or removing its objects.
-- squawk-ignore ban-drop-schema
DROP SCHEMA backends;
