-- +goose Up
-- Move row-rule operations into their own schema.
-- Preserve grants and update callers to the moved functions.
-- The same release updates callers while PostgreSQL preserves column identity.
-- squawk-ignore renaming-column,prefer-robust-stmts
ALTER TABLE config.rls RENAME COLUMN unit_type TO attribute;

ALTER TABLE config.rls
    -- squawk-ignore renaming-object,prefer-robust-stmts
    RENAME CONSTRAINT rls_unit_type_check
    TO rls_attribute_check;
ALTER TABLE config.rls
    -- squawk-ignore renaming-object,prefer-robust-stmts
    RENAME CONSTRAINT rls_table_name_column_name_unit_type_key
    TO rls_table_name_column_name_attribute_key;

CREATE SCHEMA rls;

COMMENT ON SCHEMA rls IS
'Row-rule operations for configuration tables
The logic of the row rules: list, replace, write and reach. The rules live in config.rls.';

-- +goose ENVSUB ON
GRANT USAGE ON SCHEMA rls TO "${AUTH_USER_ROLE}";

-- +goose ENVSUB OFF
-- Move the helper identities and update their search paths together.
-- +goose StatementBegin
DO $$
BEGIN
    ALTER FUNCTION data_proxy.groups() SET SCHEMA rls;
    ALTER FUNCTION rls.groups() SET search_path = pg_catalog, config, pg_temp;
    ALTER FUNCTION data_proxy.write_rls(table_name text, GROUPS jsonb) SET SCHEMA rls;
    ALTER FUNCTION rls.write_rls(table_name text, GROUPS jsonb) RENAME TO write;
    ALTER FUNCTION rls.write(table_name text, GROUPS jsonb) SET search_path = pg_catalog, config, pg_temp;
    ALTER FUNCTION data_proxy.rules() SET SCHEMA rls;
    ALTER FUNCTION rls.rules() RENAME TO LIST;
    ALTER FUNCTION rls.list() SET search_path = pg_catalog, config, pg_temp;
    ALTER FUNCTION data_proxy.replace_rls(table_name text, GROUPS jsonb) SET SCHEMA rls;
    ALTER FUNCTION rls.replace_rls(table_name text, GROUPS jsonb) RENAME TO REPLACE;
    ALTER FUNCTION rls.replace(table_name text, GROUPS jsonb) SET search_path = pg_catalog, config, pg_temp;
    ALTER FUNCTION data_proxy.mine_table(table_name text) SET SCHEMA rls;
    ALTER FUNCTION rls.mine_table(table_name text) RENAME TO reaches;
END
$$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION rls.groups()
    RETURNS TABLE (
        table_name text,
        sort_order integer,
        grp jsonb)
    LANGUAGE sql
    STABLE
    SECURITY DEFINER
    SET search_path TO 'pg_catalog',
    'config',
    'pg_temp'
    AS $function$
    SELECT
        r.table_name,
        min(r.sort_order) AS sort_order,
        jsonb_build_object('conditions', jsonb_agg(jsonb_build_object('column', r.column_name, 'attribute', r.attribute)
            ORDER BY r.sort_order)) AS grp
    FROM
        config.rls AS r
    GROUP BY
        r.table_name,
        coalesce(r.rule_group::text, 'alone-' || r.id::text),
        r.rule_group
$function$;

-- +goose StatementEnd

-- The bodies name the old schema. Postgres stores the text of a SQL function and the text of a plpgsql function, so
-- each caller is redefined with the new names.
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION rls.write(table_name text, GROUPS jsonb)
    RETURNS void
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'config', 'pg_temp'
    AS $function$
DECLARE
    grp jsonb;
    condition jsonb;
    conditions jsonb;
    condition_count integer;
    place integer := 0;
    number integer := 0;
BEGIN
    IF jsonb_typeof(GROUPS) IS DISTINCT FROM 'array' THEN
        RAISE EXCEPTION 'The rules must be a JSON array'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;

    DELETE FROM config.rls AS r
    WHERE r.table_name = write.table_name;

    FOR grp IN
    SELECT
        jsonb_array_elements(GROUPS)
        LOOP
            IF NOT grp ? 'conditions' AND grp ? 'column' THEN
                grp := jsonb_build_object('conditions', jsonb_build_array(grp));
            END IF;

            conditions := grp -> 'conditions';
            IF jsonb_typeof(conditions) IS DISTINCT FROM 'array' THEN
                RAISE EXCEPTION 'A rule needs a list of one condition or more'
                    USING ERRCODE = 'invalid_parameter_value';
            END IF;

            condition_count := jsonb_array_length(conditions);
            IF condition_count < 1 THEN
                RAISE EXCEPTION 'A rule needs a list of one condition or more'
                    USING ERRCODE = 'invalid_parameter_value';
            END IF;

            IF condition_count > 1 THEN
                number := number + 1;
            END IF;

            FOR condition IN
            SELECT
                jsonb_array_elements(conditions)
                LOOP
                    IF jsonb_typeof(condition) IS DISTINCT FROM 'object' OR EXISTS (
                        SELECT FROM jsonb_object_keys(condition) AS k WHERE k NOT IN ('column', 'attribute')
                    ) THEN
                        RAISE EXCEPTION 'A condition accepts only column and attribute'
                            USING ERRCODE = 'invalid_parameter_value';
                    END IF;

                    place := place + 1;

                    INSERT INTO config.rls(table_name, column_name, attribute, rule_group, sort_order)
                        VALUES (write.table_name, condition ->> 'column', condition ->> 'attribute', CASE WHEN condition_count > 1 THEN
                                number
                            END, place);
                END LOOP;
        END LOOP;
END
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION rls.list()
    RETURNS TABLE (
        table_name text,
        groups jsonb)
    LANGUAGE plpgsql
    STABLE
    SECURITY DEFINER
    SET search_path = pg_catalog,
    config,
    pg_temp
    AS $$
BEGIN
    IF NOT rbac.can('read_config') THEN
        RAISE EXCEPTION 'The token lacks the read_config permission'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    RETURN QUERY
    SELECT
        w.table_name,
        jsonb_agg(w.grp ORDER BY w.sort_order)
    FROM
        rls.groups() AS w
WHERE
    rls.reaches(w.table_name)
GROUP BY
    w.table_name;
END
$$;

CREATE OR REPLACE FUNCTION rls.replace(table_name text, GROUPS jsonb)
    RETURNS void
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path = pg_catalog, config, pg_temp
    AS $$
BEGIN
    IF NOT(rbac.can('create_config') AND rbac.can('delete_config')) THEN
        RAISE EXCEPTION 'The token lacks the create_config and delete_config permissions'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    IF NOT rls.reaches(replace.table_name) THEN
        RAISE EXCEPTION 'The table is not in a schema of the token'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    PERFORM
        rls.write(replace.table_name, GROUPS);
END
$$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.sync_config()
    RETURNS jsonb
    LANGUAGE sql
    STABLE
    AS $function$
    WITH grouped AS(
        SELECT
            w.*
        FROM
            rls.groups() AS w
        WHERE
            EXISTS(
                SELECT
                FROM
                    config.tables AS t
                WHERE
                    t.name = w.table_name)
),
rules AS(
    SELECT
        table_name,
        jsonb_agg(grp ORDER BY sort_order) AS rls
    FROM
        grouped
    GROUP BY
        table_name
),
members AS(
    SELECT
        t.schema,
        jsonb_agg(jsonb_build_object('name', t.name, 'strategy', t.strategy, 'n', t.n, 'fallback', nullif(t.fallback, FALSE), 'cache_ttl', t.cache_ttl, 'rls', r.rls, 'ducklake', nullif(jsonb_strip_nulls(jsonb_build_object('partitioning', t.partitioning, 'sort', to_jsonb(t.sort))), '{}'))
        ORDER BY t.name) AS tables
    FROM
        config.tables AS t
        LEFT JOIN rules AS r ON t.name = r.table_name
    GROUP BY
        t.schema)
    SELECT
        jsonb_build_object('schemas', coalesce(jsonb_object_agg(s.name, jsonb_strip_nulls(jsonb_build_object('source', jsonb_build_object('type', s.source, 'settings', s.settings), 'claim', s.claim, 'ducklake', nullif(jsonb_strip_nulls(jsonb_build_object('encrypted', nullif(s.encrypted, FALSE))), '{}'), 'tables', coalesce(m.tables, '[]'::jsonb)))), '{}'::jsonb))
    FROM
        config.schemas AS s
    LEFT JOIN members AS m ON s.name = m.schema
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.import_config(document jsonb)
    RETURNS void
    LANGUAGE plpgsql
    AS $function$
BEGIN
    IF document IS NULL OR jsonb_typeof(document) <> 'object' THEN
        RAISE EXCEPTION 'The configuration document must be an object'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF EXISTS(
        SELECT
        FROM
            jsonb_object_keys(document) AS k
        WHERE
            k NOT IN('projects', 'schemas')) THEN
    RAISE EXCEPTION 'The configuration document has an unknown field'
        USING ERRCODE = 'invalid_parameter_value';
END IF;
        IF NOT rbac.can('import_config') THEN
            RAISE EXCEPTION 'The token lacks the import_config permission'
                USING ERRCODE = 'insufficient_privilege';
        END IF;

    INSERT INTO config.projects(name)
    SELECT
        p.key
    FROM
        jsonb_each(coalesce(document -> 'projects', '{}'::jsonb)) AS p
WHERE
    p.key <> 'default'
    AND NOT EXISTS(
        SELECT
        FROM
            config.projects AS c
        WHERE
            c.name = p.key);

    INSERT INTO config.schemas(project, short_name, source, settings, claim, encrypted)
    SELECT
        s.project,
        s.short_name,
        coalesce(s.body #>> '{source,type}', 'bigquery'),
        s.body #> '{source,settings}',
        s.body ->> 'claim',
        coalesce((s.body #>> '{ducklake,encrypted}')::boolean, FALSE)
    FROM
        data_proxy.import_schemas(document) AS s
ON CONFLICT(name)
    DO UPDATE SET
        source = excluded.source,
        settings = excluded.settings,
        claim = excluded.claim,
        encrypted = excluded.encrypted;

    INSERT INTO config.tables(name, schema, strategy, n, fallback, cache_ttl, partitioning, sort)
    SELECT
        t.name,
        s.name,
        coalesce(t.strategy, 'full'),
        t.n,
        coalesce(t.fallback, FALSE),
        t.cache_ttl,
        t.ducklake -> 'partitioning',
        nullif(ARRAY(
                SELECT
                    jsonb_array_elements_text(t.ducklake -> 'sort')), '{}')
    FROM
        data_proxy.import_schemas(document) AS s
    CROSS JOIN LATERAL jsonb_to_recordset(s.body -> 'tables') AS t(name text,
        strategy text,
        n integer,
        fallback boolean,
        cache_ttl integer,
        ducklake jsonb)
ON CONFLICT(name)
    DO UPDATE SET
        strategy = excluded.strategy,
        n = excluded.n,
        fallback = excluded.fallback,
        cache_ttl = excluded.cache_ttl,
        partitioning = excluded.partitioning,
        sort = excluded.sort;

        PERFORM
            rls.write(t.name, coalesce(t.rls, '[]'::jsonb))
        FROM
            data_proxy.import_schemas(document) AS s
    CROSS JOIN LATERAL jsonb_to_recordset(s.body -> 'tables') AS t(name text,
        rls jsonb);
END
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION config.rules()
    RETURNS TABLE (
        "table" text,
        groups jsonb)
    LANGUAGE sql
    STABLE
    SET search_path TO 'pg_catalog',
    'pg_temp'
    AS $function$
    SELECT
        table_name,
        GROUPS
    FROM
        rls.list()
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION config.rules("table" text, GROUPS jsonb)
    RETURNS void
    LANGUAGE sql
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $function$
    SELECT
        rls.replace($1, $2)
$function$;

-- +goose StatementEnd
-- The four row policies of config.rls keep working: a policy stores the function by OID, and the OID does not change.
COMMENT ON FUNCTION rls.list() IS
'List the row rules in the reach of the caller';

COMMENT ON FUNCTION rls.replace(text, jsonb) IS
'Replace the row rules of one table
Checks the token for the schema of the table.';

COMMENT ON FUNCTION rls.write(text, jsonb) IS
'Write the row rules of one table
Private helper of rls.replace().';

COMMENT ON FUNCTION rls.reaches(text) IS
'Tell whether the token reaches the schema of a table';

-- +goose Down

-- squawk-ignore renaming-column,prefer-robust-stmts
ALTER TABLE config.rls RENAME COLUMN attribute TO unit_type;
ALTER TABLE config.rls
    -- squawk-ignore renaming-object,prefer-robust-stmts
    RENAME CONSTRAINT rls_attribute_check
    TO rls_unit_type_check;
ALTER TABLE config.rls
    -- squawk-ignore renaming-object,prefer-robust-stmts
    RENAME CONSTRAINT rls_table_name_column_name_attribute_key
    TO rls_table_name_column_name_unit_type_key;


-- The same release updates callers while PostgreSQL preserves object identity.
-- squawk-ignore renaming-object,prefer-robust-stmts
ALTER FUNCTION rls.reaches(table_name text) RENAME TO mine_table;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION rls.mine_table(table_name text) SET SCHEMA data_proxy;

-- The same release updates callers while PostgreSQL preserves object identity.
-- squawk-ignore renaming-object,prefer-robust-stmts
ALTER FUNCTION rls.replace(table_name text, GROUPS jsonb) RENAME TO replace_rls;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION rls.replace_rls(table_name text, GROUPS jsonb) SET SCHEMA data_proxy;

-- The same release updates callers while PostgreSQL preserves object identity.
-- squawk-ignore renaming-object,prefer-robust-stmts
ALTER FUNCTION rls.list() RENAME TO rules;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION rls.rules() SET SCHEMA data_proxy;

-- The same release updates callers while PostgreSQL preserves object identity.
-- squawk-ignore renaming-object,prefer-robust-stmts
ALTER FUNCTION rls.write(table_name text, GROUPS jsonb) RENAME TO write_rls;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION rls.write_rls(table_name text, GROUPS jsonb) SET SCHEMA data_proxy;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION rls.groups() SET SCHEMA data_proxy;

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.groups()
    RETURNS TABLE (
        table_name text,
        sort_order integer,
        grp jsonb)
    LANGUAGE sql
    STABLE
    SECURITY DEFINER
    SET search_path TO 'pg_catalog',
    'console',
    'pg_temp'
    AS $function$
    SELECT
        r.table_name,
        min(r.sort_order) AS sort_order,
        jsonb_build_object('conditions', jsonb_agg(jsonb_build_object('column', r.column_name, 'unit_type', r.unit_type)
            ORDER BY r.sort_order)) AS grp
    FROM
        config.rls AS r
    GROUP BY
        r.table_name,
        coalesce(r.rule_group::text, 'alone-' || r.id::text),
        r.rule_group
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.write_rls(table_name text, GROUPS jsonb)
    RETURNS void
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'console', 'pg_temp'
    AS $function$
DECLARE
    grp jsonb;
    condition jsonb;
    conditions jsonb;
    condition_count integer;
    place integer := 0;
    number integer := 0;
BEGIN
    IF jsonb_typeof(GROUPS) IS DISTINCT FROM 'array' THEN
        RAISE EXCEPTION 'The rules must be a JSON array'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;

    DELETE FROM config.rls AS r
    WHERE r.table_name = write_rls.table_name;

    FOR grp IN
    SELECT
        jsonb_array_elements(GROUPS)
        LOOP
            IF NOT grp ? 'conditions' AND grp ? 'column' THEN
                grp := jsonb_build_object('conditions', jsonb_build_array(grp));
            END IF;

            conditions := grp -> 'conditions';
            IF jsonb_typeof(conditions) IS DISTINCT FROM 'array' THEN
                RAISE EXCEPTION 'A rule needs a list of one condition or more'
                    USING ERRCODE = 'invalid_parameter_value';
            END IF;

            condition_count := jsonb_array_length(conditions);
            IF condition_count < 1 THEN
                RAISE EXCEPTION 'A rule needs a list of one condition or more'
                    USING ERRCODE = 'invalid_parameter_value';
            END IF;

            IF condition_count > 1 THEN
                number := number + 1;
            END IF;

            FOR condition IN
            SELECT
                jsonb_array_elements(conditions)
                LOOP
                    place := place + 1;

                    INSERT INTO config.rls(table_name, column_name, unit_type, rule_group, sort_order)
                        VALUES (write_rls.table_name, condition ->> 'column', condition ->> 'unit_type', CASE WHEN condition_count > 1 THEN
                                number
                            END, place);
                END LOOP;
        END LOOP;
END
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.rules()
    RETURNS TABLE (
        table_name text,
        groups jsonb)
    LANGUAGE plpgsql
    STABLE
    SECURITY DEFINER
    SET search_path TO 'pg_catalog',
    'console',
    'pg_temp'
    AS $function$
BEGIN
    IF NOT rbac.can('read_config') THEN
        RAISE EXCEPTION 'The token lacks the read_config permission'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    RETURN QUERY
    SELECT
        w.table_name,
        jsonb_agg(w.grp ORDER BY w.sort_order)
    FROM
        data_proxy.groups() AS w
WHERE
    data_proxy.mine_table(w.table_name)
GROUP BY
    w.table_name;
END
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.replace_rls(table_name text, GROUPS jsonb)
    RETURNS void
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'console', 'pg_temp'
    AS $function$
BEGIN
    IF NOT(rbac.can('create_config') AND rbac.can('delete_config')) THEN
        RAISE EXCEPTION 'The token lacks the create_config and delete_config permissions'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    IF NOT data_proxy.mine_table(replace_rls.table_name) THEN
        RAISE EXCEPTION 'The table is not in a schema of the token'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    PERFORM
        data_proxy.write_rls(replace_rls.table_name, GROUPS);
END
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.sync_config()
    RETURNS jsonb
    LANGUAGE sql
    STABLE
    AS $function$
    WITH grouped AS(
        SELECT
            w.*
        FROM
            data_proxy.groups() AS w
        WHERE
            EXISTS(
                SELECT
                FROM
                    config.tables AS t
                WHERE
                    t.name = w.table_name)
),
rules AS(
    SELECT
        table_name,
        jsonb_agg(grp ORDER BY sort_order) AS rls
    FROM
        grouped
    GROUP BY
        table_name
),
members AS(
    SELECT
        t.schema,
        jsonb_agg(jsonb_build_object('name', t.name, 'strategy', t.strategy, 'n', t.n, 'fallback', nullif(t.fallback, FALSE), 'cache_ttl', t.cache_ttl, 'rls', r.rls, 'ducklake', nullif(jsonb_strip_nulls(jsonb_build_object('partitioning', t.partitioning, 'sort', to_jsonb(t.sort))), '{}'))
        ORDER BY t.name) AS tables
    FROM
        config.tables AS t
        LEFT JOIN rules AS r ON t.name = r.table_name
    GROUP BY
        t.schema)
    SELECT
        jsonb_build_object('schemas', coalesce(jsonb_object_agg(s.name, jsonb_strip_nulls(jsonb_build_object('source', jsonb_build_object('type', s.source, 'settings', s.settings), 'claim', s.claim, 'ducklake', nullif(jsonb_strip_nulls(jsonb_build_object('encrypted', nullif(s.encrypted, FALSE))), '{}'), 'tables', coalesce(m.tables, '[]'::jsonb)))), '{}'::jsonb))
    FROM
        config.schemas AS s
    LEFT JOIN members AS m ON s.name = m.schema
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.import_config(document jsonb)
    RETURNS void
    LANGUAGE plpgsql
    AS $function$
BEGIN
    IF document IS NULL OR jsonb_typeof(document) <> 'object' THEN
        RAISE EXCEPTION 'The configuration document must be an object'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF EXISTS(
        SELECT
        FROM
            jsonb_object_keys(document) AS k
        WHERE
            k NOT IN('projects', 'schemas')) THEN
    RAISE EXCEPTION 'The configuration document has an unknown field'
        USING ERRCODE = 'invalid_parameter_value';
END IF;
        IF NOT rbac.can('import_config') THEN
            RAISE EXCEPTION 'The token lacks the import_config permission'
                USING ERRCODE = 'insufficient_privilege';
        END IF;

    INSERT INTO config.projects(name)
    SELECT
        p.key
    FROM
        jsonb_each(coalesce(document -> 'projects', '{}'::jsonb)) AS p
WHERE
    p.key <> 'default'
    AND NOT EXISTS(
        SELECT
        FROM
            config.projects AS c
        WHERE
            c.name = p.key);

    INSERT INTO config.schemas(project, short_name, source, settings, claim, encrypted)
    SELECT
        s.project,
        s.short_name,
        coalesce(s.body #>> '{source,type}', 'bigquery'),
        s.body #> '{source,settings}',
        s.body ->> 'claim',
        coalesce((s.body #>> '{ducklake,encrypted}')::boolean, FALSE)
    FROM
        data_proxy.import_schemas(document) AS s
ON CONFLICT(name)
    DO UPDATE SET
        source = excluded.source,
        settings = excluded.settings,
        claim = excluded.claim,
        encrypted = excluded.encrypted;

    INSERT INTO config.tables(name, schema, strategy, n, fallback, cache_ttl, partitioning, sort)
    SELECT
        t.name,
        s.name,
        coalesce(t.strategy, 'full'),
        t.n,
        coalesce(t.fallback, FALSE),
        t.cache_ttl,
        t.ducklake -> 'partitioning',
        nullif(ARRAY(
                SELECT
                    jsonb_array_elements_text(t.ducklake -> 'sort')), '{}')
    FROM
        data_proxy.import_schemas(document) AS s
    CROSS JOIN LATERAL jsonb_to_recordset(s.body -> 'tables') AS t(name text,
        strategy text,
        n integer,
        fallback boolean,
        cache_ttl integer,
        ducklake jsonb)
ON CONFLICT(name)
    DO UPDATE SET
        strategy = excluded.strategy,
        n = excluded.n,
        fallback = excluded.fallback,
        cache_ttl = excluded.cache_ttl,
        partitioning = excluded.partitioning,
        sort = excluded.sort;

        PERFORM
            data_proxy.write_rls(t.name, coalesce(t.rls, '[]'::jsonb))
        FROM
            data_proxy.import_schemas(document) AS s
    CROSS JOIN LATERAL jsonb_to_recordset(s.body -> 'tables') AS t(name text,
        rls jsonb);
END
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION config.rules()
    RETURNS TABLE (
        "table" text,
        groups jsonb)
    LANGUAGE sql
    STABLE
    SET search_path TO 'pg_catalog',
    'pg_temp'
    AS $function$
    SELECT
        table_name,
        GROUPS
    FROM
        data_proxy.rules()
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION config.rules("table" text, GROUPS jsonb)
    RETURNS void
    LANGUAGE sql
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $function$
    SELECT
        data_proxy.replace_rls($1, $2)
$function$;

-- +goose StatementEnd

-- Rollback removes the schema after returning or removing its objects.
-- squawk-ignore ban-drop-schema
DROP SCHEMA rls;
