-- +goose Up
-- Rewrite the owner functions of provisioning, publication and sync state for readability,
-- and correct the comments that still name a removed or moved object. The behavior stays the same.

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION schemas.add(p_schema text, p_user_role text)
    RETURNS void
    LANGUAGE plpgsql
    SET search_path = pg_catalog, pg_temp
    AS $function$
BEGIN
    EXECUTE format('CREATE SCHEMA IF NOT EXISTS %I', p_schema);
    EXECUTE format('GRANT USAGE ON SCHEMA %I TO %I', p_schema, p_user_role);
END
$function$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION schemas.remove(p_schema text)
    RETURNS void
    LANGUAGE plpgsql
    SET search_path = pg_catalog, pg_temp
    AS $function$
DECLARE
    relations text[] := ARRAY (
        SELECT c.relname
        FROM pg_class AS c
        INNER JOIN pg_namespace AS n ON n.oid = c.relnamespace
        WHERE n.nspname = p_schema
            AND c.relkind IN ('v', 'f')
    );
BEGIN
    DELETE FROM data_proxy.state
    WHERE split_part(table_name, '.', 3) = ANY (relations);

    DELETE FROM syncs.error_log
    WHERE split_part(fields ->> 'table', '.', 3) = ANY (relations);

    DELETE FROM syncs.scope
    WHERE schema_name = p_schema;

    DELETE FROM access.policies
    WHERE scope OPERATOR(public.<@) public.text2ltree(replace(p_schema, '__', '.'));

    EXECUTE format('DROP SCHEMA IF EXISTS %I CASCADE', p_schema);
END
$function$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION postgrest.serve(p_serving_role text, p_schemas text)
    RETURNS void
    LANGUAGE plpgsql
    SET search_path = pg_catalog, pg_temp
    AS $function$
BEGIN
    IF p_schemas IS NULL THEN
        EXECUTE format('ALTER ROLE %I RESET pgrst.db_schemas', p_serving_role);
    ELSE
        EXECUTE format('ALTER ROLE %I SET pgrst.db_schemas = %L', p_serving_role, p_schemas);
    END IF;
END
$function$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.unpublish(p_schema text, p_table text)
    RETURNS void
    LANGUAGE plpgsql
    SET search_path = pg_catalog, pg_temp
    AS $function$
BEGIN
    EXECUTE format('DROP FOREIGN TABLE IF EXISTS %I.%I', p_schema, p_table);

    DELETE FROM data_proxy.meta
    WHERE schema_name = p_schema
        AND table_name = p_table;
END
$function$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.published_tables(p_schemas text[])
    RETURNS TABLE (schema_name text, table_name text, signature text)
    LANGUAGE sql
    STABLE
    SET search_path = pg_catalog, pg_temp
    AS $function$
    SELECT
        n.nspname::text,
        c.relname::text,
        CASE WHEN m.table_name IS NOT NULL THEN obj_description(c.oid, 'pg_class') END
    FROM pg_class AS c
    INNER JOIN pg_namespace AS n ON n.oid = c.relnamespace
    INNER JOIN pg_foreign_table AS t ON t.ftrelid = c.oid
    INNER JOIN pg_foreign_server AS s ON s.oid = t.ftserver
    INNER JOIN pg_foreign_data_wrapper AS w ON w.oid = s.srvfdw
    LEFT JOIN data_proxy.meta AS m ON m.schema_name = n.nspname AND m.table_name = c.relname
    WHERE w.fdwname = 'pg_data_proxy'
        AND n.nspname = ANY (p_schemas)
$function$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION syncs.read_state(p_table text)
    RETURNS SETOF text
    LANGUAGE sql
    STABLE
    SET search_path = pg_catalog, pg_temp
    AS $function$
    SELECT state::text
    FROM data_proxy.state
    WHERE table_name = p_table
$function$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION syncs.write_state(p_table text, p_state jsonb)
    RETURNS void
    LANGUAGE sql
    SET search_path = pg_catalog, pg_temp
    AS $function$
    INSERT INTO data_proxy.state (table_name, state)
    VALUES (p_table, p_state)
    ON CONFLICT (table_name) DO UPDATE
    SET state = excluded.state
$function$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION syncs.delete_removed_state(p_kept jsonb)
    RETURNS void
    LANGUAGE plpgsql
    SET search_path = pg_catalog, pg_temp
    AS $function$
BEGIN
    DELETE FROM data_proxy.state
    WHERE table_name NOT IN (SELECT jsonb_array_elements_text(p_kept));

    DELETE FROM syncs.error_log
    WHERE fields ->> 'table' NOT IN (SELECT jsonb_array_elements_text(p_kept));
END
$function$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION syncs.record_error(p_reason text, p_fields jsonb)
    RETURNS void
    LANGUAGE sql
    SET search_path = pg_catalog, pg_temp
    AS $function$
    INSERT INTO syncs.error_log (reason, fields)
    VALUES (p_reason, p_fields)
$function$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION syncs.record_scope(p_rows jsonb)
    RETURNS void
    LANGUAGE sql
    SET search_path = pg_catalog, pg_temp
    AS $function$
    INSERT INTO syncs.scope (workflow_id, run_id, schema_name, table_name)
    SELECT r.workflow_id, r.run_id, r.schema_name, r.table_name
    FROM jsonb_to_recordset(p_rows) AS r (
        workflow_id text, run_id text, schema_name text, table_name text
    )
    ON CONFLICT DO NOTHING
$function$;
-- +goose StatementEnd

COMMENT ON TABLE rbac.known IS
'Every permission of migrations/rbac.json
rbac.install() replaces the rows at each load. rbac.can() raises for a name that is not in the table.';

COMMENT ON TABLE syncs.error_log IS
'Errors that the sync recorded
The views of the schema syncs read them.';

COMMENT ON TABLE syncs.scope IS
'Schemas and tables that each workflow covers
syncs.sees() reads it to decide whether a token sees a workflow.';

COMMENT ON SCHEMA rbac IS
'Permission checks of the request roles
Loads the rules of migrations/rbac.json from the token claims and answers rbac.can() and rbac.reaches().';

COMMENT ON FUNCTION access.normalize_interval() IS
'Trigger: check and normalize a range grant
Calls access.validate_interval() and raises for an invalid range.';

COMMENT ON FUNCTION config.rules(text, jsonb) IS
'Replace the row rules of one table
Calls rls.replace(), which checks the token.';

COMMENT ON FUNCTION postgrest.reload() IS
'Reload PostgREST after every standby replays
Waits with postgrest.wait_for_standbys(), then sends NOTIFY pgrst.';

COMMENT ON FUNCTION rbac.can(text) IS
'Tell whether the current role holds a permission
Raises PT500 for a permission that rbac.known does not list.';

COMMENT ON FUNCTION rbac.known_permissions() IS
'List every permission of migrations/rbac.json
rbac.can() calls it only for a permission that the token does not hold.';

COMMENT ON FUNCTION syncs.control_run(text, text) IS
'Queue a cancel or resume of a run
The action is cancel_run or resume_run. Checks the token with syncs.guard_run() first.';

COMMENT ON FUNCTION syncs.control_schedule(text, text) IS
'Queue a pause or resume of a schedule
Checks the token with syncs.guard_schedule() first.';

COMMENT ON FUNCTION syncs.retry_run(text) IS
'Queue a new run with the scope of a finished run
Checks the token with syncs.guard_run() first. Returns the new run id.';

-- +goose Down
-- The rewrite changes no behavior, so a rollback keeps the new text.
SELECT 1;
