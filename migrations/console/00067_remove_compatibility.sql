-- +goose Up
-- Remove the compatibility names of the previous release and the schema console.
-- Callers use rbac.reaches, the policies table, api views and config.permissions().

-- The callers of rbac.mine use rbac.reaches, which has the same contract.
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION syncs.sees(workflow text, partition_key text)
    RETURNS boolean
    LANGUAGE plpgsql
    STABLE
    SECURITY DEFINER
    SET search_path = pg_catalog, pg_temp
    AS $function$
BEGIN
    RETURN rbac.reaches(partition_key)
        OR EXISTS (
            SELECT
            FROM syncs.scope AS s
            WHERE s.workflow_id = workflow
                AND rbac.reaches(s.schema_name)
        );
END
$function$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION rls.reaches(table_name text)
    RETURNS boolean
    LANGUAGE sql
    STABLE
    AS $function$
    SELECT EXISTS (
        SELECT
        FROM config.tables AS t
        WHERE t.name = table_name
            AND rbac.reaches(t.schema)
    )
$function$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION syncs.start_scope(
    schemas text[] DEFAULT '{}'::text[], tables text[] DEFAULT '{}'::text[]
)
    RETURNS text[]
    LANGUAGE plpgsql
    STABLE
    SECURITY DEFINER
    SET search_path = pg_catalog, pg_temp
    AS $function$
DECLARE
    scope text[] := schemas;
BEGIN
    IF NOT rbac.can('start_sync') THEN
        RAISE EXCEPTION 'The token lacks the start_sync permission'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    IF cardinality(scope) = 0 AND cardinality(tables) > 0 THEN
        scope := ARRAY (
            SELECT DISTINCT t.schema
            FROM config.tables AS t
            WHERE t.name = ANY (tables)
        );
    ELSIF cardinality(scope) = 0 THEN
        scope := ARRAY (
            SELECT s.name
            FROM config.schemas AS s
            WHERE rbac.reaches(s.name)
            ORDER BY s.name
        );
    END IF;

    IF cardinality(scope) = 0
        OR EXISTS (
            SELECT
            FROM unnest(scope) AS s (name)
            WHERE NOT rbac.reaches(s.name)
        )
        OR EXISTS (
            SELECT
            FROM unnest(tables) AS n (name)
            LEFT JOIN config.tables AS t ON n.name = t.name
            WHERE t.name IS NULL OR NOT rbac.reaches(t.schema)
        ) THEN
        RAISE EXCEPTION 'The token has no access to what the run asks for'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    RETURN scope;
END
$function$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION syncs.retry_run(run text)
    RETURNS text
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path = pg_catalog, pg_temp
    AS $function$
DECLARE
    scope text[];
BEGIN
    PERFORM syncs.guard_run(
        run, ARRAY['SUCCESS', 'ERROR', 'CANCELLED', 'MAX_RECOVERY_ATTEMPTS_EXCEEDED']
    );

    scope := ARRAY (
        SELECT DISTINCT s.schema_name
        FROM syncs.scope AS s
        WHERE s.run_id = run
            AND rbac.reaches(s.schema_name)
        ORDER BY s.schema_name
    );

    IF cardinality(scope) = 0 THEN
        RAISE EXCEPTION 'The run has no schema that the token reaches'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    RETURN syncs.start_sync(scope, '{}');
END
$function$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION syncs.guard_schedule(target text)
    RETURNS void
    LANGUAGE plpgsql
    STABLE
    SECURITY DEFINER
    SET search_path = pg_catalog, pg_temp
    AS $function$
DECLARE
    target_schema text := syncs.schedule_schema(target);
BEGIN
    IF NOT rbac.can('control_sync') THEN
        RAISE EXCEPTION 'The token lacks the control_sync permission'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    IF target_schema IS NULL
        OR NOT rbac.reaches(target_schema)
        OR NOT EXISTS (
            SELECT
            FROM config.schemas AS s
            WHERE s.name = target_schema
        )
        OR NOT EXISTS (
            SELECT
            FROM dbos.workflow_schedules AS w
            WHERE w.schedule_name = target
        ) THEN
        RAISE EXCEPTION 'No such schedule'
            USING ERRCODE = 'PT404';
    END IF;
END
$function$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION access.reaches(p_scope ltree)
    RETURNS boolean
    LANGUAGE sql
    STABLE
    SET search_path = pg_catalog, public
    AS $function$
    SELECT
        CASE nlevel(p_scope)
            WHEN 0 THEN FALSE
            WHEN 1 THEN
                rbac.reaches(NULL, p_scope::text)
                AND (
                    'grant_all' = ANY (nullif(current_setting('rbac.permissions', TRUE), '')::text[])
                    OR '*' = ANY (nullif(current_setting('rbac.schemas', TRUE), '')::text[])
                )
            ELSE
                rbac.reaches(
                    subpath(p_scope, 0, 1)::text || '__' || subpath(p_scope, 1, 1)::text,
                    subpath(p_scope, 0, 1)::text
                )
        END
$function$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION rbac.apply(
 p_rules jsonb, p_source_hash text, p_anonymous_role text
)
 RETURNS void
 LANGUAGE plpgsql
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
DECLARE
    problem text;
    role_name text;
BEGIN
    SET LOCAL jit = off;

    CREATE TEMP TABLE rbac_in_roles AS
    SELECT
        r.name,
        coalesce(r.inherits, '{}') AS inherits,
        coalesce(r.permissions, '{}') AS permissions
    FROM jsonb_to_recordset(p_rules -> 'roles') AS r (name text, inherits text[], permissions text[]);

    CREATE TEMP TABLE rbac_in_known AS
    SELECT action.key || '_' || subject.key AS permission
    FROM jsonb_each(p_rules -> 'permissions') AS subject
    CROSS JOIN LATERAL jsonb_each(subject.value) AS action
    WHERE action.key <> 'description';

    SELECT name INTO problem FROM rbac_in_roles GROUP BY name HAVING count(*) > 1 LIMIT 1;
    IF problem IS NOT NULL THEN
        RAISE EXCEPTION 'rbac: the role % is defined twice', problem;
    END IF;

    SELECT r.name || ' inherits ' || p INTO problem
    FROM rbac_in_roles AS r CROSS JOIN LATERAL unnest(r.inherits) AS p
    WHERE p NOT IN (SELECT name FROM rbac_in_roles)
    LIMIT 1;
    IF problem IS NOT NULL THEN
        RAISE EXCEPTION 'rbac: unknown role in inherits: %', problem;
    END IF;

    SELECT r.name || ' holds ' || p INTO problem
    FROM rbac_in_roles AS r CROSS JOIN LATERAL unnest(r.permissions) AS p
    WHERE p NOT IN (SELECT permission FROM rbac_in_known)
    LIMIT 1;
    IF problem IS NOT NULL THEN
        RAISE EXCEPTION 'rbac: unknown permission in a role: %', problem;
    END IF;

    WITH RECURSIVE reach (role, ancestor) AS (
        SELECT r.name, p FROM rbac_in_roles AS r CROSS JOIN LATERAL unnest(r.inherits) AS p
        UNION
        SELECT reach.role, p
        FROM reach
        INNER JOIN rbac_in_roles AS r ON r.name = reach.ancestor
        CROSS JOIN LATERAL unnest(r.inherits) AS p
    )
    SELECT role INTO problem FROM reach WHERE role = ancestor LIMIT 1;
    IF problem IS NOT NULL THEN
        RAISE EXCEPTION 'rbac: the inheritance of the role % has a cycle', problem;
    END IF;

    WITH RECURSIVE closure (role, ancestor) AS (
        SELECT name, name FROM rbac_in_roles
        UNION
        SELECT closure.role, p
        FROM closure
        INNER JOIN rbac_in_roles AS r ON r.name = closure.ancestor
        CROSS JOIN LATERAL unnest(r.inherits) AS p
    ),

    effective AS (
        SELECT closure.role AS name, array_agg(DISTINCT held COLLATE "C" ORDER BY held COLLATE "C") AS permissions
        FROM closure
        INNER JOIN rbac_in_roles AS r ON r.name = closure.ancestor
        CROSS JOIN LATERAL unnest(r.permissions) AS held
        GROUP BY closure.role
    )

    INSERT INTO rbac.roles (name, permissions)
    SELECT r.name, coalesce(e.permissions, '{}')
    FROM rbac_in_roles AS r
    LEFT JOIN effective AS e ON r.name = e.name
    ON CONFLICT (name) DO UPDATE
    SET permissions = excluded.permissions;

    DELETE FROM rbac.roles WHERE name NOT IN (SELECT name FROM rbac_in_roles);

    DELETE FROM rbac.known WHERE permission NOT IN (SELECT permission FROM rbac_in_known);
    INSERT INTO rbac.known (permission) SELECT permission FROM rbac_in_known ON CONFLICT DO NOTHING;

    FOREACH role_name IN ARRAY ARRAY(SELECT name FROM rbac_in_roles) || p_anonymous_role LOOP
        EXECUTE format('GRANT USAGE ON SCHEMA rbac TO %I', role_name);
        EXECUTE format(
            'GRANT EXECUTE ON FUNCTION rbac.load(), rbac.can(text), rbac.reaches(text), '
            'rbac.reaches(text, text), rbac.whole(text), rbac.unknown(text), rbac.known_permissions() '
            'TO %I',
            role_name
        );
    END LOOP;

    EXECUTE format('COMMENT ON TABLE rbac.roles IS %L', 'sha256:' || p_source_hash);

    DROP TABLE rbac_in_roles, rbac_in_known;

    UPDATE rbac.revision SET value = value + 1;
END
$function$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION schemas.plan(p_serving_role text)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
WITH names AS (
    SELECT name FROM config.schemas
),
setting AS (
    SELECT coalesce(max(substring(s FROM '^pgrst\.db_schemas=(.*)$')), '') AS value
    FROM pg_db_role_setting AS r
    INNER JOIN pg_roles AS o ON r.setrole = o.oid
    CROSS JOIN LATERAL unnest(r.setconfig) AS s
    WHERE o.rolname = p_serving_role
)
SELECT jsonb_build_object(
    'names', coalesce((SELECT jsonb_agg(name ORDER BY name COLLATE "C") FROM names), '[]'),
    'pending', coalesce((
        SELECT jsonb_agg(name ORDER BY name COLLATE "C") FROM names
        WHERE to_regnamespace(quote_ident(name)) IS NULL
    ), '[]'),
    'removed', coalesce((
        SELECT jsonb_agg(nspname ORDER BY nspname COLLATE "C") FROM pg_namespace
        WHERE nspname ~ '^[a-z][a-z0-9]*__' AND nspname NOT IN (SELECT name FROM names)
    ), '[]'),
    'served', array_to_string(
        ARRAY(SELECT name FROM names ORDER BY name COLLATE "C")
        || ARRAY['config', 'syncs', 'api', 'access'], ','
    ),
    'current', (SELECT value FROM setting)
)
$function$;
-- +goose StatementEnd

-- No caller names the wrappers after the functions above, so the drops lose nothing.
-- squawk-ignore ban-drop-function
DROP FUNCTION rbac.mine(text, text);

-- squawk-ignore ban-drop-function
DROP FUNCTION rbac.mine(text);

-- The provider and the console read the table access.policies.
-- squawk-ignore ban-drop-view
DROP VIEW access.policy;

-- squawk-ignore ban-drop-view
DROP VIEW console.health;

-- squawk-ignore ban-drop-view
DROP VIEW console.synced;

-- squawk-ignore ban-drop-function
DROP FUNCTION console.permissions();

-- squawk-ignore ban-drop-schema
DROP SCHEMA console;

-- +goose Down
-- The down part restores the schema and the compatibility names.
CREATE SCHEMA console;

COMMENT ON SCHEMA console IS
'Compatibility views and functions of the previous release
Wrappers of api.health, api.synced and config.permissions().';

-- +goose ENVSUB ON
GRANT USAGE ON SCHEMA console TO "${AUTH_ANON_ROLE}", "${AUTH_USER_ROLE}";

ALTER DEFAULT PRIVILEGES FOR ROLE "${PGUSER}" IN SCHEMA console
GRANT SELECT ON TABLES TO "${AUTH_USER_ROLE}";

ALTER DEFAULT PRIVILEGES FOR ROLE "${PGUSER}" IN SCHEMA console
GRANT EXECUTE ON FUNCTIONS TO "${AUTH_USER_ROLE}";
-- +goose ENVSUB OFF

CREATE VIEW console.health WITH (security_invoker = TRUE) AS
SELECT
    name,
    schema_exists,
    view_count
FROM api.health;

CREATE VIEW console.synced WITH (security_invoker = TRUE) AS
SELECT
    schema,
    name,
    synced,
    signature,
    partition_count
FROM api.synced;

-- +goose StatementBegin
CREATE FUNCTION console.permissions()
    RETURNS text[]
    LANGUAGE sql
    STABLE
    SET search_path = pg_catalog, pg_temp
    AS $$ SELECT config.permissions() $$;
-- +goose StatementEnd

COMMENT ON VIEW console.health IS 'Compatibility view of api.health';

COMMENT ON VIEW console.synced IS 'Compatibility view of api.synced';

COMMENT ON FUNCTION console.permissions() IS 'Compatibility wrapper of config.permissions()';

CREATE VIEW access.policy WITH (security_invoker = TRUE) AS
SELECT
    subject,
    scope,
    unit_type,
    unit_id,
    range
FROM access.policies;

COMMENT ON VIEW access.policy IS 'Compatibility view of access.policies';

-- +goose ENVSUB ON
GRANT SELECT, INSERT, UPDATE, DELETE ON access.policy TO "${AUTH_USER_ROLE}";
-- +goose ENVSUB OFF

-- +goose StatementBegin
CREATE FUNCTION rbac.mine(schema_name text) RETURNS boolean
    LANGUAGE sql STABLE PARALLEL SAFE
    AS $$ SELECT rbac.reaches(schema_name) $$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE FUNCTION rbac.mine(schema_name text, project_name text) RETURNS boolean
    LANGUAGE sql STABLE PARALLEL SAFE
    AS $$ SELECT rbac.reaches(schema_name, project_name) $$;
-- +goose StatementEnd

COMMENT ON FUNCTION rbac.mine(text) IS 'Legacy wrapper of rbac.reaches(text)';

COMMENT ON FUNCTION rbac.mine(text, text) IS 'Legacy wrapper of rbac.reaches(text, text)';

REVOKE ALL ON FUNCTION rbac.mine(text), rbac.mine(text, text) FROM public;

-- Every role that runs rbac.reaches ran rbac.mine.
-- +goose StatementBegin
DO $$
DECLARE
    role_name text;
BEGIN
    FOR role_name IN
        SELECT rolname FROM pg_roles
        WHERE has_function_privilege(rolname, 'rbac.reaches(text)', 'EXECUTE')
            AND rolname <> current_user
    LOOP
        EXECUTE format(
            'GRANT EXECUTE ON FUNCTION rbac.mine(text), rbac.mine(text, text) TO %I', role_name
        );
    END LOOP;
END
$$;
-- +goose StatementEnd

-- The previous release served the schema console too.
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION schemas.plan(p_serving_role text)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO 'pg_catalog', 'pg_temp'
AS $function$
WITH names AS (
    SELECT name FROM config.schemas
),
setting AS (
    SELECT coalesce(max(substring(s FROM '^pgrst\.db_schemas=(.*)$')), '') AS value
    FROM pg_db_role_setting AS r
    INNER JOIN pg_roles AS o ON r.setrole = o.oid
    CROSS JOIN LATERAL unnest(r.setconfig) AS s
    WHERE o.rolname = p_serving_role
)
SELECT jsonb_build_object(
    'names', coalesce((SELECT jsonb_agg(name ORDER BY name COLLATE "C") FROM names), '[]'),
    'pending', coalesce((
        SELECT jsonb_agg(name ORDER BY name COLLATE "C") FROM names
        WHERE to_regnamespace(quote_ident(name)) IS NULL
    ), '[]'),
    'removed', coalesce((
        SELECT jsonb_agg(nspname ORDER BY nspname COLLATE "C") FROM pg_namespace
        WHERE nspname ~ '^[a-z][a-z0-9]*__' AND nspname NOT IN (SELECT name FROM names)
    ), '[]'),
    'served', array_to_string(
        ARRAY(SELECT name FROM names ORDER BY name COLLATE "C")
        || ARRAY['config', 'console', 'syncs', 'api', 'access'], ','
    ),
    'current', (SELECT value FROM setting)
)
$function$;
-- +goose StatementEnd
