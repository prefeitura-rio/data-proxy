-- +goose Up
-- noqa: disable=PRS,CP02,RF05,LT05
-- Gives the management API resource names: config, rules, sync, schedule and files.
-- Preview and apply share one import path. Helpers move outside served schemas,
-- and generated change feeds use start and end. Existing workflow names and data
-- remain unchanged. Down restores the previous RPC contract and function grants.

-- +goose StatementBegin
CREATE PROCEDURE data_proxy.move_rpc_helpers(p_forward boolean)
LANGUAGE plpgsql AS $$
DECLARE
    item record;
    fn record;
    old_schema text;
    new_schema text;
BEGIN
    FOR item IN SELECT * FROM (VALUES
            ('config', 'import_preview', '(jsonb)'),
            ('config', 'import_schemas', '(jsonb)'),
            ('config', 'mine_table', '(text)'),
            ('config', 'scopes', '()'),
            ('config', 'rules', '()'),
            ('config', 'replace_rls', '(text,jsonb)'),
            ('console', 'username', '()'),
            ('console', 'start_scope', '(text[],text[])'),
            ('console', 'guard_run', '(text,text[])'),
            ('console', 'control_run', '(text,text)'),
            ('console', 'guard_schedule', '(text)'),
            ('console', 'control_schedule', '(text,text)'),
            ('console', 'schedule_schema', '(text)'),
            ('console', 'start_sync', '(text[],text[])'),
            ('console', 'cancel_run', '(text)'),
            ('console', 'resume_run', '(text)'),
            ('console', 'retry_run', '(text)'),
            ('console', 'pause_schedule', '(text)'),
            ('console', 'resume_schedule', '(text)'),
            ('console', 'set_schedule', '(text,text)'),
            ('console', 'table_files', '(text,text)'),
            ('access', 'covers', '(public.ltree,text)'),
            ('access', 'in_reach', '(public.ltree)')
    ) AS moves(schema_name, name, arguments)
    LOOP
        old_schema := CASE WHEN p_forward THEN item.schema_name ELSE 'data_proxy' END;
        new_schema := CASE WHEN p_forward THEN 'data_proxy' ELSE item.schema_name END;
        EXECUTE format('ALTER FUNCTION %I.%I%s SET SCHEMA %I', old_schema, item.name, item.arguments, new_schema);
    END LOOP;
    FOR fn IN
        SELECT p.oid FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
        WHERE n.nspname IN ('config', 'console', 'access', 'data_proxy') AND p.prokind = 'f'
    LOOP
        FOR item IN SELECT * FROM (VALUES
            ('config', 'import_preview', '(jsonb)'),
            ('config', 'import_schemas', '(jsonb)'),
            ('config', 'mine_table', '(text)'),
            ('config', 'scopes', '()'),
            ('config', 'rules', '()'),
            ('config', 'replace_rls', '(text,jsonb)'),
            ('console', 'username', '()'),
            ('console', 'start_scope', '(text[],text[])'),
            ('console', 'guard_run', '(text,text[])'),
            ('console', 'control_run', '(text,text)'),
            ('console', 'guard_schedule', '(text)'),
            ('console', 'control_schedule', '(text,text)'),
            ('console', 'schedule_schema', '(text)'),
            ('console', 'start_sync', '(text[],text[])'),
            ('console', 'cancel_run', '(text)'),
            ('console', 'resume_run', '(text)'),
            ('console', 'retry_run', '(text)'),
            ('console', 'pause_schedule', '(text)'),
            ('console', 'resume_schedule', '(text)'),
            ('console', 'set_schedule', '(text,text)'),
            ('console', 'table_files', '(text,text)'),
            ('access', 'covers', '(public.ltree,text)'),
            ('access', 'in_reach', '(public.ltree)')
        ) AS moves(schema_name, name, arguments)
        LOOP
            old_schema := CASE WHEN p_forward THEN item.schema_name ELSE 'data_proxy' END;
            new_schema := CASE WHEN p_forward THEN 'data_proxy' ELSE item.schema_name END;
            IF (SELECT prosrc FROM pg_proc WHERE oid = fn.oid) ~ ('\y' || old_schema || '\.' || item.name || '\y') THEN
                EXECUTE regexp_replace(pg_get_functiondef(fn.oid),
                    '\y' || old_schema || '\.' || item.name || '\y', new_schema || '.' || item.name, 'g');
            END IF;
        END LOOP;
    END LOOP;
END
$$;
-- +goose StatementEnd
REVOKE ALL ON PROCEDURE data_proxy.move_rpc_helpers(boolean) FROM PUBLIC;
CALL data_proxy.move_rpc_helpers(TRUE);

ALTER FUNCTION config.config(jsonb, jsonb) RENAME TO apply_config;
ALTER FUNCTION config.apply_config(jsonb, jsonb) SET SCHEMA data_proxy;

-- Capture only audit identifiers written by this import session. Other editors may
-- commit concurrently, so a global high-water mark would include their changes.
-- +goose StatementBegin
CREATE FUNCTION data_proxy.capture_change() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    captured text := current_setting('config.capture', TRUE);
BEGIN
    IF captured IS NOT NULL AND captured <> '' THEN
        PERFORM set_config('config.capture', (captured::jsonb || to_jsonb(NEW.id))::text, TRUE);
    END IF;
    RETURN NULL;
END
$$;
-- +goose StatementEnd
REVOKE ALL ON FUNCTION data_proxy.capture_change() FROM PUBLIC;
CREATE TRIGGER capture_change AFTER INSERT ON config.audit
FOR EACH ROW EXECUTE FUNCTION data_proxy.capture_change();

-- +goose StatementBegin
CREATE FUNCTION config.config(document jsonb, preview boolean DEFAULT FALSE) RETURNS jsonb
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    previous_capture text := current_setting('config.capture', TRUE);
    changes jsonb;
BEGIN
    IF preview IS NULL THEN
        RAISE EXCEPTION 'Preview must be true or false' USING ERRCODE = 'invalid_parameter_value';
    END IF;
    PERFORM set_config('config.capture', '[]', TRUE);
    BEGIN
        PERFORM data_proxy.apply_config(document => document);
        WITH changed AS (
            SELECT h.object, h.schema_name, h.key, h.action, h.old_row, h.new_row
            FROM config.audit h
            WHERE h.id IN (
                SELECT value::bigint FROM jsonb_array_elements_text(current_setting('config.capture')::jsonb)
            )
        ), plain AS (
            SELECT c.object, c.schema_name, c.key,
                CASE WHEN c.action = 'update'
                    AND (c.old_row - 'updated_at' - 'updated_by') = (c.new_row - 'updated_at' - 'updated_by')
                    THEN 'unchanged' ELSE c.action END AS action
            FROM changed c WHERE c.object <> 'rls'
        ), rules AS (
            SELECT c.object, c.schema_name, c.key,
                CASE WHEN bool_or(c.action = 'delete') AND bool_or(c.action = 'insert') THEN
                    CASE WHEN max(c.old_row ->> 'unit_type') FILTER (WHERE c.action = 'delete')
                        IS NOT DISTINCT FROM max(c.new_row ->> 'unit_type') FILTER (WHERE c.action = 'insert')
                        THEN 'unchanged' ELSE 'update' END
                    WHEN bool_or(c.action = 'insert') THEN 'insert' ELSE 'delete' END AS action
            FROM changed c WHERE c.object = 'rls' GROUP BY c.object, c.schema_name, c.key
        )
        SELECT coalesce(jsonb_agg(to_jsonb(c) ORDER BY c.schema_name, c.object, c.key), '[]'::jsonb)
        INTO changes FROM (SELECT * FROM plain UNION ALL SELECT * FROM rules) c;
        IF preview THEN
            RAISE EXCEPTION 'The preview rolls the import back' USING ERRCODE = 'PV001';
        END IF;
    EXCEPTION WHEN SQLSTATE 'PV001' THEN NULL;
    END;
    PERFORM set_config('config.capture', coalesce(previous_capture, ''), TRUE);
    RETURN jsonb_build_object('preview', preview, 'changes', changes);
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE FUNCTION config.rules() RETURNS TABLE ("table" text, groups jsonb) -- noqa: RF06
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT table_name, groups FROM data_proxy.rules()
$$;
-- +goose StatementEnd
-- +goose StatementBegin
CREATE FUNCTION config.rules("table" text, groups jsonb) RETURNS void
LANGUAGE sql SET search_path = pg_catalog, pg_temp AS $$
    SELECT data_proxy.replace_rls($1, $2)
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE FUNCTION console.sync(id text DEFAULT NULL) RETURNS SETOF console.runs
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT r.* FROM console.runs r WHERE $1 IS NULL OR r.id = $1
$$;
-- +goose StatementEnd
-- +goose StatementBegin
CREATE FUNCTION console.sync(action text, id text DEFAULT NULL, schemas text[] DEFAULT NULL, tables text[] DEFAULT NULL)
RETURNS jsonb LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    result text := id;
BEGIN
    IF action IS NULL OR action NOT IN ('start', 'cancel', 'resume', 'retry') THEN
        RAISE EXCEPTION 'Unknown sync action' USING ERRCODE = 'PT400';
    END IF;
    IF action = 'start' THEN
        IF id IS NOT NULL THEN
            RAISE EXCEPTION 'Start does not accept an id' USING ERRCODE = 'PT400';
        END IF;
        result := data_proxy.start_sync(coalesce(schemas, '{}'), coalesce(tables, '{}'));
    ELSE
        IF id IS NULL OR btrim(id) = '' OR schemas IS NOT NULL OR tables IS NOT NULL THEN
            RAISE EXCEPTION 'This sync action needs an id and accepts no schemas or tables' USING ERRCODE = 'PT400';
        END IF;
        CASE action
            WHEN 'cancel' THEN PERFORM data_proxy.cancel_run(id);
            WHEN 'resume' THEN PERFORM data_proxy.resume_run(id);
            WHEN 'retry' THEN result := data_proxy.retry_run(id);
        END CASE;
    END IF;
    RETURN jsonb_build_object('action', action, 'id', result);
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE FUNCTION console.schedule(name text DEFAULT NULL) RETURNS SETOF console.schedules
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT s.* FROM console.schedules s WHERE $1 IS NULL OR s.name = $1
$$;
-- +goose StatementEnd
-- +goose StatementBegin
CREATE FUNCTION console.schedule(action text, name text DEFAULT NULL, cron text DEFAULT NULL) RETURNS jsonb
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF action IS NULL OR action NOT IN ('set', 'pause', 'resume') OR name IS NULL OR btrim(name) = '' THEN
        RAISE EXCEPTION 'A schedule action and name are required' USING ERRCODE = 'PT400';
    END IF;
    IF action = 'set' THEN
        IF cron IS NULL OR btrim(cron) = '' THEN
            RAISE EXCEPTION 'Set needs a cron expression' USING ERRCODE = 'PT400';
        END IF;
        PERFORM data_proxy.set_schedule(name, cron);
    ELSE
        IF cron IS NOT NULL THEN
            RAISE EXCEPTION 'Only set accepts a cron expression' USING ERRCODE = 'PT400';
        END IF;
        IF action = 'pause' THEN PERFORM data_proxy.pause_schedule(name);
        ELSE PERFORM data_proxy.resume_schedule(name);
        END IF;
    END IF;
    RETURN jsonb_build_object('action', action, 'name', name);
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE FUNCTION console.files("schema" text, "table" text)
RETURNS TABLE (path text, size_bytes bigint, delete_file text)
LANGUAGE sql STABLE SET search_path = pg_catalog, pg_temp AS $$
    SELECT * FROM data_proxy.table_files($1, $2)
$$;
-- +goose StatementEnd

REVOKE ALL ON FUNCTION config.config(jsonb, boolean), config.rules(), config.rules(text, jsonb),
console.sync(text), console.sync(text, text, text[], text[]), console.schedule(text),
console.schedule(text, text, text), console.files(text, text) FROM PUBLIC;
-- +goose ENVSUB ON
GRANT EXECUTE ON FUNCTION config.config(jsonb, boolean), config.rules(), config.rules(text, jsonb),
console.sync(text), console.sync(text, text, text[], text[]), console.schedule(text),
console.schedule(text, text, text), console.files(text, text) TO "${AUTH_USER_ROLE}";
-- +goose ENVSUB OFF

-- PostgreSQL cannot replace input argument names in place. Recreate only generated
-- wrappers, and restore their owners, comments and exact execution grants.
-- +goose StatementBegin
CREATE PROCEDURE data_proxy.rename_change_arguments(p_forward boolean)
LANGUAGE plpgsql AS $$
DECLARE
    fn record;
    permission record;
    definition text;
    signature text;
BEGIN
    FOR fn IN
        SELECT p.*, n.nspname, obj_description(p.oid, 'pg_proc') AS description
        FROM pg_proc p JOIN pg_namespace n ON n.oid = p.pronamespace
        JOIN config.schemas s ON s.name = n.nspname
        WHERE p.proname = 'changes' AND p.proargtypes = '25 20 20'::oidvector
            AND p.proargnames[2] = CASE WHEN p_forward THEN 'start_snapshot' ELSE 'start' END
    LOOP
        definition := pg_get_functiondef(fn.oid);
        IF p_forward THEN
            definition := regexp_replace(definition, '\ystart_snapshot\y', '"start"', 'g');
            definition := regexp_replace(definition, '\yend_snapshot\y', '"end"', 'g');
        ELSE
            definition := regexp_replace(definition, '"?\ystart\y"?', 'start_snapshot', 'g');
            definition := regexp_replace(definition, '"?\yend\y"?', 'end_snapshot', 'g');
        END IF;
        signature := format('%I.changes(text,bigint,bigint)', fn.nspname);
        EXECUTE 'DROP FUNCTION ' || signature;
        EXECUTE definition;
        FOR permission IN
            SELECT DISTINCT grantee FROM aclexplode((SELECT coalesce(proacl, acldefault('f', proowner)) FROM pg_proc WHERE oid = signature::regprocedure))
        LOOP
            EXECUTE format('REVOKE ALL ON FUNCTION %s FROM %s', signature,
                CASE WHEN permission.grantee = 0 THEN 'PUBLIC' ELSE quote_ident(pg_get_userbyid(permission.grantee)) END);
        END LOOP;
        EXECUTE format('ALTER FUNCTION %s OWNER TO %I', signature, pg_get_userbyid(fn.proowner));
        FOR permission IN SELECT * FROM aclexplode(coalesce(fn.proacl, acldefault('f', fn.proowner)))
        LOOP
            EXECUTE format('GRANT EXECUTE ON FUNCTION %s TO %s%s', signature,
                CASE WHEN permission.grantee = 0 THEN 'PUBLIC' ELSE quote_ident(pg_get_userbyid(permission.grantee)) END,
                CASE WHEN permission.is_grantable THEN ' WITH GRANT OPTION' ELSE '' END);
        END LOOP;
        EXECUTE format('COMMENT ON FUNCTION %s IS %L', signature, fn.description);
    END LOOP;
END
$$;
-- +goose StatementEnd
REVOKE ALL ON PROCEDURE data_proxy.rename_change_arguments(boolean) FROM PUBLIC;
CALL data_proxy.rename_change_arguments(TRUE);

-- +goose Down
-- noqa: disable=PRS,CP02,RF05,LT05
CALL data_proxy.rename_change_arguments(FALSE);
DROP PROCEDURE data_proxy.rename_change_arguments(boolean);
DROP FUNCTION console.files(text, text);
DROP FUNCTION console.schedule(text, text, text);
DROP FUNCTION console.schedule(text);
DROP FUNCTION console.sync(text, text, text[], text[]);
DROP FUNCTION console.sync(text);
DROP FUNCTION config.rules(text, jsonb);
DROP FUNCTION config.rules();
DROP FUNCTION config.config(jsonb, boolean);
DROP TRIGGER capture_change ON config.audit;
DROP FUNCTION data_proxy.capture_change();
ALTER FUNCTION data_proxy.apply_config(jsonb, jsonb) SET SCHEMA config;
ALTER FUNCTION config.apply_config(jsonb, jsonb) RENAME TO config;
CALL data_proxy.move_rpc_helpers(FALSE);
DROP PROCEDURE data_proxy.move_rpc_helpers(boolean);
