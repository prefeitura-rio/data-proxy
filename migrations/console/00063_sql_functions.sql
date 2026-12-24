-- +goose Up
-- Centralize owner-only provisioning, reconciliation and sync SQL.

-- Replace the chart-installed procedure with a parameterized migration-owned operation.
-- squawk-ignore ban-drop-function
DROP PROCEDURE IF EXISTS data_proxy.recover_orphaned_workflows(jsonb, interval);

-- +goose StatementBegin
CREATE FUNCTION rbac.apply(
    p_rules jsonb, p_source_hash text, p_anonymous_role text
) RETURNS void
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $function$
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

    FOR role_name IN SELECT name FROM rbac_in_roles LOOP
        EXECUTE format('GRANT USAGE ON SCHEMA rbac TO %I', role_name);
        EXECUTE format(
            'GRANT EXECUTE ON FUNCTION rbac.load(), rbac.can(text), rbac.reaches(text), rbac.reaches(text, text), rbac.mine(text), rbac.mine(text, text), rbac.whole(text), rbac.unknown(text), rbac.known_permissions() TO %I',
            role_name
        );
    END LOOP;

    EXECUTE format('COMMENT ON TABLE rbac.roles IS %L', 'sha256:' || p_source_hash);

    DROP TABLE rbac_in_roles, rbac_in_known;


UPDATE rbac.revision SET value = value + 1;

EXECUTE format('GRANT USAGE ON SCHEMA rbac TO %I', p_anonymous_role);
EXECUTE format('GRANT EXECUTE ON FUNCTION rbac.load(), rbac.can(text), rbac.reaches(text), rbac.reaches(text, text), rbac.mine(text), rbac.mine(text, text), rbac.whole(text), rbac.unknown(text), rbac.known_permissions() TO %I', p_anonymous_role);
END
$function$;
-- +goose StatementEnd
REVOKE ALL ON FUNCTION rbac.apply(jsonb, text, text) FROM public;
COMMENT ON FUNCTION rbac.apply(jsonb, text, text) IS 'Validate and atomically replace role permissions and advance the access revision';

-- +goose StatementBegin
CREATE FUNCTION rbac.verify(
    p_roles text[], p_anonymous_role text, p_serving_role text
) RETURNS void
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $function$
DECLARE
    expected text[] := p_roles;
    request_roles text[] := array_append(p_roles, p_anonymous_role);
    problems text[];
BEGIN
    SELECT coalesce(array_agg(problem ORDER BY problem), '{}') INTO problems
    FROM (
        SELECT format('the role %s does not exist', e.role_name) AS problem
        FROM unnest(expected) AS e (role_name)
        WHERE NOT EXISTS (SELECT FROM pg_roles AS r WHERE r.rolname = e.role_name)

        UNION ALL
        SELECT format('%s can log in', rolname)
        FROM pg_roles WHERE rolname = ANY(expected) AND rolcanlogin

        UNION ALL
        SELECT format('%s is a superuser', rolname)
        FROM pg_roles WHERE rolname = ANY(expected) AND rolsuper

        UNION ALL
        SELECT format('%s is not in rbac.roles', e.role_name)
        FROM unnest(expected) AS e (role_name)
        WHERE NOT EXISTS (SELECT FROM rbac.roles AS r WHERE r.name = e.role_name)

        UNION ALL
        SELECT format('%s is in rbac.roles, but not in the file', r.name)
        FROM rbac.roles AS r WHERE r.name <> ALL(expected)

        UNION ALL
        SELECT format('%s is not a member of %s', p_serving_role, e.role_name)
        FROM unnest(request_roles) AS e (role_name)
        WHERE EXISTS (SELECT FROM pg_roles AS r WHERE r.rolname = e.role_name)
            AND NOT EXISTS (
                SELECT FROM pg_auth_members AS m
                INNER JOIN pg_roles AS granted ON granted.oid = m.roleid
                INNER JOIN pg_roles AS member ON member.oid = m.member
                WHERE member.rolname = p_serving_role AND granted.rolname = e.role_name
            )

        UNION ALL
        SELECT format('%s is a member of %s, which the file does not list', p_serving_role, granted.rolname)
        FROM pg_auth_members AS membership
        INNER JOIN pg_roles AS granted ON granted.oid = membership.roleid
        INNER JOIN pg_roles AS member ON member.oid = membership.member
        WHERE member.rolname = p_serving_role
            AND granted.rolname <> ALL(request_roles)

        UNION ALL
        SELECT format('%s inherits the rights of its roles', rolname)
        FROM pg_roles WHERE rolname = p_serving_role AND rolinherit

        UNION ALL
        SELECT format('%s can not log in', rolname)
        FROM pg_roles WHERE rolname = p_serving_role AND NOT rolcanlogin
    ) AS found;

    IF cardinality(problems) > 0 THEN
        RAISE EXCEPTION 'rbac: the roles of the database differ from the rules: %', array_to_string(problems, '; ');
    END IF;
END
$function$;
-- +goose StatementEnd
REVOKE ALL ON FUNCTION rbac.verify(text[], text, text) FROM public;
COMMENT ON FUNCTION rbac.verify(text[], text, text) IS 'Refuse request roles or serving memberships that differ from the configured rules';

-- +goose StatementBegin
CREATE FUNCTION rbac.install(
    p_rules jsonb, p_source_hash text, p_anonymous_role text,
    p_baseline_role text, p_serving_role text
) RETURNS void
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $function$
DECLARE
    role_names text[] := ARRAY(SELECT r.name FROM jsonb_to_recordset(p_rules -> 'roles') AS r (name text));
    role_name text;
BEGIN
    -- Roles belong to the cluster, so concurrent installs on one cluster take turns.
    PERFORM pg_advisory_xact_lock(hashtext('rbac-install'));
    FOREACH role_name IN ARRAY role_names LOOP
        IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = role_name) THEN
            EXECUTE format('CREATE ROLE %I NOLOGIN', role_name);
        END IF;
        IF role_name <> p_baseline_role THEN
            EXECUTE format('GRANT %I TO %I', p_baseline_role, role_name);
        END IF;
        EXECUTE format('GRANT %I TO %I', role_name, p_serving_role);
    END LOOP;
    FOREACH role_name IN ARRAY role_names || ARRAY[p_anonymous_role, p_baseline_role] LOOP
        IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = role_name AND 'statement_timeout=15s' = ANY(coalesce(rolconfig, '{}'))) THEN
            EXECUTE format('ALTER ROLE %I SET statement_timeout = %L', role_name, '15s');
        END IF;
    END LOOP;
    EXECUTE format('GRANT %I TO %I', p_anonymous_role, p_serving_role);

    PERFORM rbac.apply(p_rules, p_source_hash, p_anonymous_role);
    PERFORM rbac.verify(role_names, p_anonymous_role, p_serving_role);
END
$function$;
-- +goose StatementEnd
REVOKE ALL ON FUNCTION rbac.install(jsonb, text, text, text, text) FROM public;
COMMENT ON FUNCTION rbac.install(jsonb, text, text, text, text) IS
'Create the request roles of the rules, join them to the baseline and serving roles, load the rules and verify the roles';

-- +goose StatementBegin
CREATE PROCEDURE data_proxy.recover_orphaned_workflows(
    p_live_executor_ids jsonb, p_grace interval, p_application text
)
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $procedure$
DECLARE
    recovered_count integer;
BEGIN
    UPDATE dbos.workflow_status AS workflow
    SET
        status = 'ENQUEUED',
        started_at_epoch_ms = NULL,
        updated_at = (EXTRACT(epoch FROM clock_timestamp()) * 1000)::bigint
    WHERE workflow.status = 'PENDING'
      AND workflow.application_name = p_application
      AND workflow.queue_name IS NOT NULL
      AND workflow.executor_id IS NOT NULL
      AND workflow.started_at_epoch_ms < (
          EXTRACT(epoch FROM clock_timestamp() - p_grace) * 1000
      )::bigint
      AND NOT EXISTS (
          SELECT 1
          FROM jsonb_array_elements_text(p_live_executor_ids) AS live(executor_id)
          WHERE live.executor_id = workflow.executor_id
      );

    GET DIAGNOSTICS recovered_count = ROW_COUNT;
    RAISE NOTICE 'Recovered % DBOS workflows', recovered_count;
END

$procedure$;
-- +goose StatementEnd
REVOKE ALL ON PROCEDURE data_proxy.recover_orphaned_workflows(
    jsonb, interval, text
) FROM public;
COMMENT ON PROCEDURE data_proxy.recover_orphaned_workflows (jsonb, interval, text) IS
'Requeue pending workflows of one application whose executor no longer exists';

-- +goose StatementBegin
CREATE FUNCTION data_proxy.create_schema(p_schema text, p_user_role text) RETURNS void
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $function$
BEGIN
EXECUTE format('CREATE SCHEMA IF NOT EXISTS %I', p_schema);
EXECUTE format('GRANT USAGE ON SCHEMA %I TO %I', p_schema, p_user_role);
END
$function$;
-- +goose StatementEnd
REVOKE ALL ON FUNCTION data_proxy.create_schema(text, text) FROM public;
COMMENT ON FUNCTION data_proxy.create_schema(text, text) IS 'Create one application schema and grant the baseline request role usage';

-- +goose StatementBegin
CREATE FUNCTION data_proxy.remove_schema(p_schema text) RETURNS void
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $function$
BEGIN
DELETE FROM data_proxy.state
WHERE split_part(table_name, '.', 3) IN (
    SELECT c.relname FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname=p_schema AND c.relkind IN ('v','f')
);

DELETE FROM syncs.error_log
WHERE split_part(fields ->> 'table', '.', 3) IN (
    SELECT c.relname FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace WHERE n.nspname=p_schema AND c.relkind IN ('v','f')
);

DELETE FROM syncs.scope
WHERE schema_name = p_schema;

DELETE FROM access.policies
WHERE scope OPERATOR(public.<@) public.text2ltree(replace(p_schema, '__', '.'));

EXECUTE format('DROP SCHEMA IF EXISTS %I CASCADE', p_schema);
END
$function$;
-- +goose StatementEnd
REVOKE ALL ON FUNCTION data_proxy.remove_schema(text) FROM public;
COMMENT ON FUNCTION data_proxy.remove_schema(text) IS 'Remove an application schema and its sync state and scoped access grants';

-- +goose StatementBegin
CREATE FUNCTION data_proxy.serve_schemas(
    p_serving_role text, p_schemas text
) RETURNS void
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $function$
BEGIN
IF p_schemas IS NULL THEN
 EXECUTE format('ALTER ROLE %I RESET pgrst.db_schemas', p_serving_role);
ELSE
 EXECUTE format('ALTER ROLE %I SET pgrst.db_schemas = %L', p_serving_role, p_schemas);
END IF;
END
$function$;
-- +goose StatementEnd
REVOKE ALL ON FUNCTION data_proxy.serve_schemas(text, text) FROM public;
COMMENT ON FUNCTION data_proxy.serve_schemas(text, text) IS 'Set or reset the serving login schema list';

-- +goose StatementBegin
CREATE FUNCTION data_proxy.provision_plan(p_serving_role text) RETURNS jsonb
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $function$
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
REVOKE ALL ON FUNCTION data_proxy.provision_plan(text) FROM public;
COMMENT ON FUNCTION data_proxy.provision_plan(text) IS 'Plan the provisioning: the configured schemas, the missing ones, the orphans and the served list';

-- The C policy renderer replaced this function, and nothing calls it.
-- squawk-ignore ban-drop-function
DROP FUNCTION data_proxy.rls_where(text, text, text, jsonb, boolean);

-- +goose StatementBegin
CREATE FUNCTION data_proxy.unpublish(p_schema text, p_table text) RETURNS void
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $function$
BEGIN
EXECUTE format('DROP FOREIGN TABLE IF EXISTS %I.%I', p_schema, p_table);
DELETE FROM data_proxy.meta WHERE schema_name=p_schema AND table_name=p_table;
END
$function$;
-- +goose StatementEnd
REVOKE ALL ON FUNCTION data_proxy.unpublish(text, text) FROM public;
COMMENT ON FUNCTION data_proxy.unpublish(text, text) IS 'Remove a managed foreign table and its publication metadata together';

-- +goose StatementBegin
CREATE FUNCTION data_proxy.published_tables(p_schemas text[]) RETURNS TABLE (
    schema_name text, table_name text, signature text
)
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $function$
SELECT n.nspname::text,c.relname::text,
 CASE WHEN m.table_name IS NOT NULL THEN obj_description(c.oid,'pg_class') END
FROM pg_class c JOIN pg_namespace n ON n.oid=c.relnamespace
JOIN pg_foreign_table t ON t.ftrelid=c.oid
JOIN pg_foreign_server s ON s.oid=t.ftserver
JOIN pg_foreign_data_wrapper w ON w.oid=s.srvfdw
LEFT JOIN data_proxy.meta m ON m.schema_name=n.nspname AND m.table_name=c.relname
WHERE w.fdwname='pg_data_proxy' AND n.nspname=ANY(p_schemas)
$function$;
-- +goose StatementEnd
REVOKE ALL ON FUNCTION data_proxy.published_tables(text[]) FROM public;
COMMENT ON FUNCTION data_proxy.published_tables(text[]) IS 'List managed foreign tables and signatures only when publication metadata exists';

-- +goose StatementBegin
CREATE FUNCTION data_proxy.read_state(p_table text) RETURNS SETOF text
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $function$
SELECT state::text FROM data_proxy.state WHERE table_name=p_table
$function$;
-- +goose StatementEnd
REVOKE ALL ON FUNCTION data_proxy.read_state(text) FROM public;
COMMENT ON FUNCTION data_proxy.read_state(text) IS 'Read committed sync state for one source table';

-- +goose StatementBegin
CREATE FUNCTION data_proxy.write_state(p_table text, p_state jsonb) RETURNS void
LANGUAGE sql SET search_path = pg_catalog, pg_temp AS $function$
INSERT INTO data_proxy.state(table_name,state) VALUES(p_table,p_state)
ON CONFLICT(table_name) DO UPDATE SET state=excluded.state
$function$;
-- +goose StatementEnd
REVOKE ALL ON FUNCTION data_proxy.write_state(text, jsonb) FROM public;
COMMENT ON FUNCTION data_proxy.write_state(text, jsonb) IS 'Write sync state for one source table without committing the caller transaction';

-- +goose StatementBegin
CREATE FUNCTION data_proxy.delete_removed_state(p_kept jsonb) RETURNS void
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $function$
BEGIN
DELETE FROM data_proxy.state WHERE table_name NOT IN (SELECT jsonb_array_elements_text(p_kept));
DELETE FROM syncs.error_log WHERE fields->>'table' NOT IN (SELECT jsonb_array_elements_text(p_kept));
END
$function$;
-- +goose StatementEnd
REVOKE ALL ON FUNCTION data_proxy.delete_removed_state(jsonb) FROM public;
COMMENT ON FUNCTION data_proxy.delete_removed_state(jsonb) IS 'Remove sync state and errors for source tables outside the supplied set';

-- +goose StatementBegin
CREATE FUNCTION syncs.record_error(p_reason text, p_fields jsonb) RETURNS void
LANGUAGE sql SET search_path = pg_catalog, pg_temp AS $function$
INSERT INTO syncs.error_log(reason,fields) VALUES(p_reason,p_fields)
$function$;
-- +goose StatementEnd
REVOKE ALL ON FUNCTION syncs.record_error(text, jsonb) FROM public;
COMMENT ON FUNCTION syncs.record_error(text, jsonb) IS 'Record one structured sync error';

-- +goose StatementBegin
CREATE FUNCTION syncs.record_scope(p_rows jsonb) RETURNS void
LANGUAGE sql SET search_path = pg_catalog, pg_temp AS $function$
INSERT INTO syncs.scope(workflow_id,run_id,schema_name,table_name)
SELECT r.workflow_id,r.run_id,r.schema_name,r.table_name
FROM jsonb_to_recordset(p_rows) r(workflow_id text,run_id text,schema_name text,table_name text)
ON CONFLICT DO NOTHING
$function$;
-- +goose StatementEnd
REVOKE ALL ON FUNCTION syncs.record_scope(jsonb) FROM public;
COMMENT ON FUNCTION syncs.record_scope(jsonb) IS 'Record run and extraction task scopes without duplicating existing rows';


-- Remove inherited default grants. These worker functions belong only to their owner.
-- +goose StatementBegin
DO $$
DECLARE item record;
BEGIN
 FOR item IN SELECT p.oid::regprocedure AS signature,pg_get_userbyid(a.grantee) AS role_name
 FROM pg_proc p CROSS JOIN LATERAL aclexplode(coalesce(p.proacl,acldefault('f',p.proowner))) a
 WHERE p.oid=ANY(ARRAY['rbac.apply(jsonb, text, text)'::regprocedure,'rbac.verify(text[], text, text)'::regprocedure,'data_proxy.create_schema(text, text)'::regprocedure,'data_proxy.remove_schema(text)'::regprocedure,'data_proxy.serve_schemas(text, text)'::regprocedure,'data_proxy.unpublish(text, text)'::regprocedure,'data_proxy.published_tables(text[])'::regprocedure,'data_proxy.read_state(text)'::regprocedure,'data_proxy.write_state(text, jsonb)'::regprocedure,'data_proxy.delete_removed_state(jsonb)'::regprocedure,'syncs.record_error(text, jsonb)'::regprocedure,'syncs.record_scope(jsonb)'::regprocedure])
   AND a.grantee<>0 AND a.grantee<>p.proowner
 LOOP
   EXECUTE format('REVOKE ALL ON FUNCTION %s FROM %I',item.signature,item.role_name);
 END LOOP;
END $$;
-- +goose StatementEnd

-- +goose Down

-- squawk-ignore ban-drop-function
DROP FUNCTION syncs.record_scope(jsonb);

-- squawk-ignore ban-drop-function
DROP FUNCTION syncs.record_error(text, jsonb);

-- squawk-ignore ban-drop-function
DROP FUNCTION data_proxy.delete_removed_state(jsonb);

-- squawk-ignore ban-drop-function
DROP FUNCTION data_proxy.write_state(text, jsonb);

-- squawk-ignore ban-drop-function
DROP FUNCTION data_proxy.read_state(text);

-- squawk-ignore ban-drop-function
DROP FUNCTION data_proxy.published_tables(text[]);

-- squawk-ignore ban-drop-function
DROP FUNCTION data_proxy.unpublish(text, text);

-- squawk-ignore ban-drop-function
DROP FUNCTION data_proxy.provision_plan(text);

-- squawk-ignore ban-drop-function
DROP FUNCTION data_proxy.serve_schemas(text, text);

-- squawk-ignore ban-drop-function
DROP FUNCTION data_proxy.remove_schema(text);

-- squawk-ignore ban-drop-function
DROP FUNCTION data_proxy.create_schema(text, text);

-- squawk-ignore ban-drop-function
DROP PROCEDURE data_proxy.recover_orphaned_workflows(jsonb, interval, text);

-- squawk-ignore ban-drop-function
DROP FUNCTION rbac.install(jsonb, text, text, text, text);

-- squawk-ignore ban-drop-function
DROP FUNCTION rbac.verify(text[], text, text);

-- squawk-ignore ban-drop-function
DROP FUNCTION rbac.apply(jsonb, text, text);
