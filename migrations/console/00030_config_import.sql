-- +goose Up
-- Import configuration documents through one validated path and support previews that
-- leave no persistent changes. Capture only this session's audit rows.

-- noqa: disable=CP02,LT05

ALTER FUNCTION console.import_schemas(document jsonb) SET SCHEMA data_proxy;
ALTER FUNCTION console.import_config(document jsonb) SET SCHEMA data_proxy;
DROP FUNCTION console.import_preview(jsonb);
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.import_schemas(document jsonb)
RETURNS TABLE (project text, short_name text, name text, body jsonb)
LANGUAGE sql
IMMUTABLE
AS $$
    SELECT i.project, i.short_name, i.project || '__' || i.short_name, i.body
    FROM (
        SELECT
            CASE WHEN strpos(s.key, '__') > 0 THEN split_part(s.key, '__', 1) ELSE 'default' END AS project,
            CASE WHEN strpos(s.key, '__') > 0 THEN substr(s.key, strpos(s.key, '__') + 2) ELSE s.key END AS short_name,
            s.value AS body
        FROM jsonb_each(coalesce(document -> 'schemas', '{}'::jsonb)) AS s
        UNION ALL
        SELECT p.key, s.key, s.value
        FROM jsonb_each(coalesce(document -> 'projects', '{}'::jsonb)) AS p
        CROSS JOIN LATERAL jsonb_each(coalesce(p.value -> 'schemas', '{}'::jsonb)) AS s
    ) AS i
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.import_config(document jsonb)
RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
    IF document IS NULL OR jsonb_typeof(document) <> 'object' THEN
        RAISE EXCEPTION 'The configuration document must be an object'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF EXISTS (
        SELECT FROM jsonb_object_keys(document) AS k
        WHERE k NOT IN ('projects', 'schemas')
    ) THEN
        RAISE EXCEPTION 'The configuration document has an unknown field'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF NOT rbac.can('import_config') THEN
        RAISE EXCEPTION 'The token lacks the import_config permission'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    INSERT INTO config.projects (name)
    SELECT p.key
    FROM jsonb_each(coalesce(document -> 'projects', '{}'::jsonb)) AS p
    WHERE
        p.key <> 'default'
        AND NOT EXISTS (SELECT FROM config.projects AS c WHERE c.name = p.key);

    INSERT INTO config.schemas (project, short_name, source, settings, claim, encrypted)
    SELECT
        s.project,
        s.short_name,
        coalesce(s.body #>> '{source,type}', 'bigquery'),
        s.body #> '{source,settings}',
        s.body ->> 'claim',
        coalesce((s.body #>> '{ducklake,encrypted}')::boolean, FALSE)
    FROM data_proxy.import_schemas(document) AS s
    ON CONFLICT (name) DO UPDATE
    SET source = excluded.source,
        settings = excluded.settings,
        claim = excluded.claim,
        encrypted = excluded.encrypted;

    INSERT INTO config.tables (
        name, schema, strategy, n, fallback, cache_ttl, partitioning, sort
    )
    SELECT
        t.name,
        s.name,
        coalesce(t.strategy, 'full'),
        t.n,
        coalesce(t.fallback, FALSE),
        t.cache_ttl,
        t.ducklake -> 'partitioning',
        nullif(ARRAY(SELECT jsonb_array_elements_text(t.ducklake -> 'sort')), '{}')
    FROM data_proxy.import_schemas(document) AS s
    CROSS JOIN LATERAL jsonb_to_recordset(s.body -> 'tables') AS t (
        name text, strategy text, n integer, fallback boolean, cache_ttl integer, ducklake jsonb
    )
    ON CONFLICT (name) DO UPDATE
    SET strategy = excluded.strategy,
        n = excluded.n,
        fallback = excluded.fallback,
        cache_ttl = excluded.cache_ttl,
        partitioning = excluded.partitioning,
        sort = excluded.sort;

    PERFORM data_proxy.write_rls(t.name, coalesce(t.rls, '[]'::jsonb))
    FROM data_proxy.import_schemas(document) AS s
    CROSS JOIN LATERAL jsonb_to_recordset(s.body -> 'tables') AS t (name text, rls jsonb);
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.capture_change()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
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

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION config.config(document jsonb, preview boolean DEFAULT FALSE)
RETURNS jsonb
LANGUAGE plpgsql
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
DECLARE
    previous_capture text := current_setting('config.capture', TRUE);
    changes jsonb;
BEGIN
    IF preview IS NULL THEN
        RAISE EXCEPTION 'Preview must be true or false' USING ERRCODE = 'invalid_parameter_value';
    END IF;
    PERFORM set_config('config.capture', '[]', TRUE);
    BEGIN
        PERFORM data_proxy.import_config(document);
        WITH changed AS (
            SELECT h.object, h.schema_name, h.key, h.action, h.old_row, h.new_row
            FROM config.audit AS h
            WHERE h.id IN (
                SELECT value::bigint
                FROM jsonb_array_elements_text(current_setting('config.capture')::jsonb)
            )
        ),

        plain AS (
            SELECT
                c.object,
                c.schema_name,
                c.key,
                CASE
                    WHEN c.action = 'update'
                        AND (c.old_row - 'updated_at' - 'updated_by')
                            = (c.new_row - 'updated_at' - 'updated_by')
                        THEN 'unchanged'
                    ELSE c.action
                END AS action
            FROM changed AS c
            WHERE c.object <> 'rls'
        ),

        rules AS (
            SELECT
                c.object,
                c.schema_name,
                c.key,
                CASE
                    WHEN bool_or(c.action = 'delete') AND bool_or(c.action = 'insert') THEN
                        CASE
                            WHEN max(c.old_row ->> 'unit_type') FILTER (WHERE c.action = 'delete')
                                IS NOT DISTINCT FROM
                                max(c.new_row ->> 'unit_type') FILTER (WHERE c.action = 'insert')
                                THEN 'unchanged'
                            ELSE 'update'
                        END
                    WHEN bool_or(c.action = 'insert') THEN 'insert'
                    ELSE 'delete'
                END AS action
            FROM changed AS c
            WHERE c.object = 'rls'
            GROUP BY c.object, c.schema_name, c.key
        )

        SELECT coalesce(
            jsonb_agg(to_jsonb(c) ORDER BY c.schema_name, c.object, c.key),
            '[]'::jsonb
        ) INTO changes
        FROM (
            SELECT * FROM plain
            UNION ALL
            SELECT * FROM rules
        ) AS c;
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

CREATE TRIGGER capture_change AFTER INSERT ON config.audit FOR EACH ROW EXECUTE FUNCTION data_proxy.capture_change();
-- noqa: disable=RF05
-- +goose ENVSUB ON

REVOKE ALL ON FUNCTION data_proxy.capture_change() FROM PUBLIC, "${AUTH_USER_ROLE}", "${AUTH_ANON_ROLE}";

REVOKE ALL ON FUNCTION config.config(document jsonb, preview boolean) FROM PUBLIC, "${AUTH_USER_ROLE}", "${AUTH_ANON_ROLE}";
GRANT EXECUTE ON FUNCTION config.config(document jsonb, preview boolean) TO "${AUTH_USER_ROLE}";

-- +goose ENVSUB OFF
-- noqa: enable=RF05

-- +goose Down
DROP TRIGGER capture_change ON config.audit;
DROP FUNCTION data_proxy.capture_change();
DROP FUNCTION config.config(document jsonb, preview boolean);
ALTER FUNCTION data_proxy.import_schemas(document jsonb) SET SCHEMA console;
ALTER FUNCTION data_proxy.import_config(document jsonb) SET SCHEMA console;

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION console.import_schemas(document jsonb)
RETURNS TABLE (project text, short_name text, name text, body jsonb)
LANGUAGE sql
IMMUTABLE
AS $$
    SELECT
        i.project,
        i.short_name,
        CASE WHEN i.project = 'default' THEN i.short_name ELSE i.project || '_' || i.short_name END,
        i.body
    FROM (
        SELECT 'default' AS project, s.key AS short_name, s.value AS body
        FROM jsonb_each(coalesce(document -> 'schemas', '{}'::jsonb)) AS s
        UNION ALL
        SELECT p.key, s.key, s.value
        FROM jsonb_each(coalesce(document -> 'projects', '{}'::jsonb)) AS p
        CROSS JOIN LATERAL jsonb_each(coalesce(p.value -> 'schemas', '{}'::jsonb)) AS s
    ) AS i
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION console.import_config(document jsonb)
RETURNS void
LANGUAGE plpgsql
AS $$
BEGIN
    IF NOT rbac.can('import_config') THEN
        RAISE EXCEPTION 'The token lacks the import_config permission'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    INSERT INTO console.projects (name)
    SELECT p.key
    FROM jsonb_each(coalesce(document -> 'projects', '{}'::jsonb)) AS p
    WHERE
        p.key <> 'default'
        AND NOT EXISTS (SELECT FROM console.projects AS c WHERE c.name = p.key);

    INSERT INTO console.schemas (project, short_name, source, settings, claim, encrypted)
    SELECT
        s.project,
        s.short_name,
        coalesce(s.body #>> '{source,type}', 'bigquery'),
        s.body #> '{source,settings}',
        s.body ->> 'claim',
        coalesce((s.body #>> '{ducklake,encrypted}')::boolean, FALSE)
    FROM console.import_schemas(document) AS s
    ON CONFLICT (name) DO UPDATE
    SET source = excluded.source,
        settings = excluded.settings,
        claim = excluded.claim,
        encrypted = excluded.encrypted;

    PERFORM rbac.load();

    INSERT INTO console.tables (
        name, schema, strategy, n, fallback, cache_ttl, partitioning, sort
    )
    SELECT
        t.name,
        s.name,
        coalesce(t.strategy, 'full'),
        t.n,
        coalesce(t.fallback, FALSE),
        t.cache_ttl,
        t.ducklake -> 'partitioning',
        nullif(ARRAY(SELECT jsonb_array_elements_text(t.ducklake -> 'sort')), '{}')
    FROM console.import_schemas(document) AS s
    CROSS JOIN LATERAL jsonb_to_recordset(s.body -> 'tables') AS t (
        name text, strategy text, n integer, fallback boolean, cache_ttl integer, ducklake jsonb
    )
    ON CONFLICT (name) DO UPDATE
    SET strategy = excluded.strategy,
        n = excluded.n,
        fallback = excluded.fallback,
        cache_ttl = excluded.cache_ttl,
        partitioning = excluded.partitioning,
        sort = excluded.sort;

    PERFORM data_proxy.write_rls(t.name, coalesce(t.rls, '[]'::jsonb))
    FROM console.import_schemas(document) AS s
    CROSS JOIN LATERAL jsonb_to_recordset(s.body -> 'tables') AS t (name text, rls jsonb);
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION console.import_preview(document jsonb)
RETURNS TABLE (object text, schema_name text, key text, action text)
LANGUAGE plpgsql
AS $$
DECLARE
    mark bigint;
    changes jsonb;
BEGIN
    IF NOT rbac.can('import_config') THEN
        RAISE EXCEPTION 'The token lacks the import_config permission'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    SELECT coalesce(max(h.id), 0) INTO mark FROM console.config_history AS h;

    BEGIN
        PERFORM console.import_config(document);

        WITH changed AS (
            SELECT h.object, h.schema_name, h.key, h.action, h.old_row, h.new_row
            FROM console.config_history AS h
            WHERE h.id > mark
        ),

        plain AS (
            SELECT
                c.object,
                c.schema_name,
                c.key,
                CASE
                    WHEN
                        c.action = 'update'
                        AND (c.old_row - 'updated_at' - 'updated_by')
                        = (c.new_row - 'updated_at' - 'updated_by')
                        THEN 'unchanged'
                    ELSE c.action
                END AS action
            FROM changed AS c
            WHERE c.object <> 'rls'
        ),

        rules AS (
            SELECT
                c.object,
                c.schema_name,
                c.key,
                CASE
                    WHEN bool_or(c.action = 'delete') AND bool_or(c.action = 'insert') THEN
                        CASE
                            WHEN
                                max(c.old_row ->> 'unit_type') FILTER (WHERE c.action = 'delete')
                                IS NOT DISTINCT FROM
                                max(c.new_row ->> 'unit_type') FILTER (WHERE c.action = 'insert')
                                THEN 'unchanged'
                            ELSE 'update'
                        END
                    WHEN bool_or(c.action = 'insert') THEN 'insert'
                    ELSE 'delete'
                END AS action
            FROM changed AS c
            WHERE c.object = 'rls'
            GROUP BY c.object, c.schema_name, c.key
        )

        SELECT coalesce(jsonb_agg(to_jsonb(r)), '[]'::jsonb) INTO changes
        FROM (
            SELECT * FROM plain
            UNION ALL
            SELECT * FROM rules
        ) AS r;

        RAISE EXCEPTION 'The preview rolls the import back' USING ERRCODE = 'PV001';
    EXCEPTION
        WHEN SQLSTATE 'PV001' THEN
            NULL;
    END;

    RETURN QUERY
    SELECT p.object, p.schema_name, p.key, p.action
    FROM jsonb_to_recordset(changes) AS p (object text, schema_name text, key text, action text)
    ORDER BY p.schema_name, p.object, p.key;
END
$$;
-- +goose StatementEnd

-- noqa: disable=RF05
-- +goose ENVSUB ON
REVOKE ALL ON FUNCTION console.import_preview(jsonb) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION console.import_preview(jsonb) TO "${AUTH_USER_ROLE}";
-- +goose ENVSUB OFF
-- noqa: enable=RF05
