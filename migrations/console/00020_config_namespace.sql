-- +goose Up
-- Move configuration tables into config and update shared SQL helpers to use the new
-- namespace. Preserve object identities, grants and dependent views.

-- noqa: disable=LT05

CREATE SCHEMA config;
COMMENT ON SCHEMA config IS
'The sync configuration: projects, schemas, tables, row rules and the audit of their changes.';

ALTER TABLE console.projects SET SCHEMA config;
ALTER TABLE console.schemas SET SCHEMA config;
ALTER TABLE console.tables SET SCHEMA config;
ALTER TABLE console.rls SET SCHEMA config;
ALTER TABLE console.config_history SET SCHEMA config;

ALTER TABLE config.config_history RENAME TO audit;
ALTER SEQUENCE config.config_history_id_seq RENAME TO audit_id_seq;
ALTER INDEX config.config_history_pkey RENAME TO audit_pkey;
ALTER INDEX config.config_history_by_time RENAME TO audit_by_time;
ALTER TABLE config.audit RENAME CONSTRAINT config_history_action_check TO audit_action_check;
ALTER TABLE config.audit RENAME CONSTRAINT config_history_object_check TO audit_object_check;
ALTER FUNCTION console.mine_table(table_name text) SET SCHEMA data_proxy;
ALTER FUNCTION console.sync_config() SET SCHEMA data_proxy;
ALTER FUNCTION console.export_config() SET SCHEMA data_proxy;
ALTER FUNCTION console.config() SET SCHEMA data_proxy;
ALTER FUNCTION data_proxy.config() RENAME TO proxy_config;
ALTER FUNCTION console.scopes() SET SCHEMA data_proxy;
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.groups()
RETURNS TABLE (table_name text, sort_order integer, grp jsonb)
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'pg_catalog', 'console', 'pg_temp'
AS $$
    SELECT
        r.table_name,
        min(r.sort_order) AS sort_order,
        jsonb_build_object(
            'conditions',
            jsonb_agg(
                jsonb_build_object('column', r.column_name, 'unit_type', r.unit_type)
                ORDER BY r.sort_order
            )
        ) AS grp
    FROM config.rls AS r
    GROUP BY r.table_name, coalesce(r.rule_group::text, 'alone-' || r.id::text), r.rule_group
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.mine_table(table_name text)
RETURNS boolean
LANGUAGE sql
STABLE
AS $$
    SELECT EXISTS (
        SELECT FROM config.tables AS t
        WHERE t.name = table_name AND rbac.mine(t.schema)
    )
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.sync_config()
RETURNS jsonb
LANGUAGE sql
STABLE
AS $$
    WITH grouped AS (
        SELECT w.* FROM data_proxy.groups() AS w
        WHERE EXISTS (SELECT FROM config.tables AS t WHERE t.name = w.table_name)
    ),

    rules AS (
        SELECT
            table_name,
            jsonb_agg(
                grp
                ORDER BY sort_order
            ) AS rls
        FROM grouped
        GROUP BY table_name
    ),

    members AS (
        SELECT
            t.schema,
            jsonb_agg(
                jsonb_build_object(
                    'name', t.name,
                    'strategy', t.strategy,
                    'n', t.n,
                    'fallback', nullif(t.fallback, FALSE),
                    'cache_ttl', t.cache_ttl,
                    'rls', r.rls,
                    'ducklake', nullif(
                        jsonb_strip_nulls(
                            jsonb_build_object(
                                'partitioning', t.partitioning, 'sort', to_jsonb(t.sort)
                            )
                        ),
                        '{}'
                    )
                )
                ORDER BY t.name
            ) AS tables
        FROM config.tables AS t
        LEFT JOIN rules AS r ON t.name = r.table_name
        GROUP BY t.schema
    )

    SELECT jsonb_build_object(
        'schemas',
        coalesce(
            jsonb_object_agg(
                s.name,
                jsonb_strip_nulls(
                    jsonb_build_object(
                        'source', jsonb_build_object('type', s.source, 'settings', s.settings),
                        'claim', s.claim,
                        'ducklake', nullif(
                            jsonb_strip_nulls(
                                jsonb_build_object('encrypted', nullif(s.encrypted, FALSE))
                            ),
                            '{}'
                        ),
                        'tables', coalesce(m.tables, '[]'::jsonb)
                    )
                )
            ),
            '{}'::jsonb
        )
    )
    FROM config.schemas AS s
    LEFT JOIN members AS m ON s.name = m.schema
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.export_config()
RETURNS jsonb
LANGUAGE sql
STABLE
AS $$
    WITH flat AS (
        SELECT data_proxy.sync_config() -> 'schemas' AS schemas
    ),

    members AS (
        SELECT
            s.project,
            jsonb_object_agg(s.short_name, f.schemas -> s.name) AS schemas
        FROM config.schemas AS s
        CROSS JOIN flat AS f
        GROUP BY s.project
    )

    SELECT jsonb_build_object(
        'projects',
        coalesce(
            jsonb_object_agg(
                p.name,
                jsonb_build_object('schemas', coalesce(m.schemas, '{}'::jsonb))
            ),
            '{}'::jsonb
        )
    )
    FROM config.projects AS p
    LEFT JOIN members AS m ON p.name = m.project
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.proxy_config()
RETURNS jsonb
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
    WITH members AS (
        SELECT
            schema,
            jsonb_agg(
                jsonb_strip_nulls(jsonb_build_object('name', name, 'cache_ttl', cache_ttl))
                ORDER BY name
            ) AS tables
        FROM config.tables
        GROUP BY schema
    ),

    document AS (
        SELECT jsonb_build_object(
            'revision', (SELECT value FROM rbac.revision),
            'schemas',
            coalesce(
                jsonb_object_agg(
                    s.name, jsonb_build_object('tables', coalesce(m.tables, '[]'::jsonb))
                ),
                '{}'::jsonb
            )
        ) AS body
        FROM config.schemas AS s
        LEFT JOIN members AS m ON s.name = m.schema
    )

    SELECT CASE
        WHEN scopes.value = '{}'::jsonb THEN document.body
        ELSE document.body || jsonb_build_object('scopes', scopes.value)
    END
    FROM document
    CROSS JOIN (SELECT data_proxy.scopes() AS value) AS scopes
$$;
-- +goose StatementEnd

-- noqa: disable=RF05
-- +goose ENVSUB ON
GRANT USAGE ON SCHEMA config TO "${AUTH_ANON_ROLE}", "${AUTH_USER_ROLE}";
ALTER DEFAULT PRIVILEGES FOR ROLE "${PGUSER}" IN SCHEMA config GRANT SELECT ON TABLES TO "${AUTH_USER_ROLE}";
ALTER DEFAULT PRIVILEGES FOR ROLE "${PGUSER}" IN SCHEMA config GRANT EXECUTE ON FUNCTIONS TO "${AUTH_USER_ROLE}";
-- +goose ENVSUB OFF
-- noqa: enable=RF05

-- +goose Down
ALTER TABLE config.projects SET SCHEMA console;
ALTER TABLE config.schemas SET SCHEMA console;
ALTER TABLE config.tables SET SCHEMA console;
ALTER TABLE config.rls SET SCHEMA console;
ALTER TABLE config.audit SET SCHEMA console;
ALTER TABLE console.audit RENAME TO config_history;
ALTER SEQUENCE console.audit_id_seq RENAME TO config_history_id_seq;
ALTER INDEX console.audit_pkey RENAME TO config_history_pkey;
ALTER INDEX console.audit_by_time RENAME TO config_history_by_time;
ALTER TABLE console.config_history RENAME CONSTRAINT audit_action_check TO config_history_action_check;
ALTER TABLE console.config_history RENAME CONSTRAINT audit_object_check TO config_history_object_check;

ALTER FUNCTION data_proxy.mine_table(table_name text) SET SCHEMA console;
ALTER FUNCTION data_proxy.sync_config() SET SCHEMA console;
ALTER FUNCTION data_proxy.export_config() SET SCHEMA console;
ALTER FUNCTION data_proxy.scopes() SET SCHEMA console;
ALTER FUNCTION data_proxy.proxy_config() RENAME TO config;
ALTER FUNCTION data_proxy.config() SET SCHEMA console;

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION console.mine_table(table_name text)
RETURNS boolean
LANGUAGE sql
STABLE
AS $$
    SELECT EXISTS (
        SELECT FROM console.tables AS t
        WHERE t.name = table_name AND rbac.mine(t.schema)
    )
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION console.sync_config()
RETURNS jsonb
LANGUAGE sql
STABLE
AS $$
    WITH grouped AS (
        SELECT w.* FROM data_proxy.groups() AS w
        WHERE EXISTS (SELECT FROM console.tables AS t WHERE t.name = w.table_name)
    ),

    rules AS (
        SELECT
            table_name,
            jsonb_agg(
                grp
                ORDER BY sort_order
            ) AS rls
        FROM grouped
        GROUP BY table_name
    ),

    members AS (
        SELECT
            t.schema,
            jsonb_agg(
                jsonb_build_object(
                    'name', t.name,
                    'strategy', t.strategy,
                    'n', t.n,
                    'fallback', nullif(t.fallback, FALSE),
                    'cache_ttl', t.cache_ttl,
                    'rls', r.rls,
                    'ducklake', nullif(
                        jsonb_strip_nulls(
                            jsonb_build_object(
                                'partitioning', t.partitioning, 'sort', to_jsonb(t.sort)
                            )
                        ),
                        '{}'
                    )
                )
                ORDER BY t.name
            ) AS tables
        FROM console.tables AS t
        LEFT JOIN rules AS r ON t.name = r.table_name
        GROUP BY t.schema
    )

    SELECT jsonb_build_object(
        'schemas',
        coalesce(
            jsonb_object_agg(
                s.name,
                jsonb_strip_nulls(
                    jsonb_build_object(
                        'source', jsonb_build_object('type', s.source, 'settings', s.settings),
                        'claim', s.claim,
                        'ducklake', nullif(
                            jsonb_strip_nulls(
                                jsonb_build_object('encrypted', nullif(s.encrypted, FALSE))
                            ),
                            '{}'
                        ),
                        'tables', coalesce(m.tables, '[]'::jsonb)
                    )
                )
            ),
            '{}'::jsonb
        )
    )
    FROM console.schemas AS s
    LEFT JOIN members AS m ON s.name = m.schema
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION console.export_config()
RETURNS jsonb
LANGUAGE sql
STABLE
AS $$
    WITH flat AS (
        SELECT console.sync_config() -> 'schemas' AS schemas
    ),

    members AS (
        SELECT
            s.project,
            jsonb_object_agg(s.short_name, f.schemas -> s.name) AS schemas
        FROM console.schemas AS s
        CROSS JOIN flat AS f
        GROUP BY s.project
    )

    SELECT jsonb_build_object(
        'projects',
        coalesce(
            jsonb_object_agg(
                p.name,
                jsonb_build_object('schemas', coalesce(m.schemas, '{}'::jsonb))
            ),
            '{}'::jsonb
        )
    )
    FROM console.projects AS p
    LEFT JOIN members AS m ON p.name = m.project
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION console.scopes()
RETURNS jsonb
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
DECLARE
    v_union text;
    v_result jsonb;
BEGIN

    IF EXISTS (
        SELECT 1 FROM console.schemas AS s
        WHERE to_regclass(format('%I.access_policy', s.name)) IS NOT NULL
            AND s.claim IS DISTINCT FROM 'preferred_username'
    ) THEN
        RETURN '{}'::jsonb;
    END IF;

    SELECT string_agg(
        format('SELECT %L AS schema_name, subject, unit_type, unit_id FROM %I.access_policy', s.name, s.name),
        ' UNION ALL '
    )
    INTO v_union
    FROM console.schemas AS s
    WHERE to_regclass(format('%I.access_policy', s.name)) IS NOT NULL;

    IF v_union IS NULL THEN
        RETURN '{}'::jsonb;
    END IF;

    EXECUTE format(
        $query$
        SELECT coalesce(jsonb_object_agg(subject, scope), '{}'::jsonb)
        FROM (
            SELECT
                subject,
                md5(string_agg(
                    schema_name || '|' || coalesce(unit_type, '') || '|' || coalesce(unit_id, ''),
                    E'\n' ORDER BY schema_name COLLATE "C", unit_type COLLATE "C", unit_id COLLATE "C"
                )) AS scope
            FROM (%s) AS grants
            WHERE subject IS NOT NULL
            GROUP BY subject
        ) AS scopes
        $query$,
        v_union
    ) INTO v_result;

    RETURN v_result;
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION console.config()
RETURNS jsonb
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
    WITH members AS (
        SELECT
            schema,
            jsonb_agg(
                jsonb_strip_nulls(jsonb_build_object('name', name, 'cache_ttl', cache_ttl))
                ORDER BY name
            ) AS tables
        FROM console.tables
        GROUP BY schema
    ),

    document AS (
        SELECT jsonb_build_object(
            'revision', (SELECT value FROM rbac.revision),
            'schemas',
            coalesce(
                jsonb_object_agg(
                    s.name, jsonb_build_object('tables', coalesce(m.tables, '[]'::jsonb))
                ),
                '{}'::jsonb
            )
        ) AS body
        FROM console.schemas AS s
        LEFT JOIN members AS m ON s.name = m.schema
    )

    SELECT CASE
        WHEN scopes.value = '{}'::jsonb THEN document.body
        ELSE document.body || jsonb_build_object('scopes', scopes.value)
    END
    FROM document
    CROSS JOIN (SELECT console.scopes() AS value) AS scopes
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.groups()
RETURNS TABLE (table_name text, sort_order integer, grp jsonb)
LANGUAGE sql
STABLE SECURITY DEFINER
SET search_path TO 'pg_catalog', 'console', 'pg_temp'
AS $$
    SELECT
        r.table_name,
        min(r.sort_order) AS sort_order,
        jsonb_build_object(
            'conditions',
            jsonb_agg(
                jsonb_build_object('column', r.column_name, 'unit_type', r.unit_type)
                ORDER BY r.sort_order
            )
        ) AS grp
    FROM console.rls AS r
    GROUP BY r.table_name, coalesce(r.rule_group::text, 'alone-' || r.id::text), r.rule_group
$$;
-- +goose StatementEnd

-- noqa: disable=RF05
-- +goose ENVSUB ON
ALTER DEFAULT PRIVILEGES FOR ROLE "${PGUSER}" IN SCHEMA config REVOKE SELECT ON TABLES FROM "${AUTH_USER_ROLE}";
ALTER DEFAULT PRIVILEGES FOR ROLE "${PGUSER}" IN SCHEMA config REVOKE EXECUTE ON FUNCTIONS FROM "${AUTH_USER_ROLE}";
-- +goose ENVSUB OFF
-- noqa: enable=RF05
DROP SCHEMA config;
