-- +goose Up
-- Publish backend-driven serving metadata and a single access interface.
-- Keep policy facts separate from ordered source coverage.
-- +goose StatementBegin
CREATE FUNCTION data_proxy.valid_backends(document jsonb)
    RETURNS boolean
    LANGUAGE plpgsql
    IMMUTABLE STRICT
    SET search_path = pg_catalog, pg_temp
    AS $function$
DECLARE
    item jsonb;
BEGIN
    IF jsonb_typeof(document) <> 'array' THEN
        RETURN FALSE;
    END IF;
    IF jsonb_array_length(document) = 0 THEN
        RETURN FALSE;
    END IF;
    FOR item IN
    SELECT
        value
    FROM
        jsonb_array_elements(document)
        LOOP
            IF jsonb_typeof(item) IS DISTINCT FROM 'object' THEN
                RETURN FALSE;
            END IF;
            IF EXISTS (
                SELECT
                FROM
                    jsonb_object_keys(item) k
                WHERE
                    k NOT IN ('backend', 'source', 'reference', 'coverage'))
                OR jsonb_typeof(item -> 'backend') IS DISTINCT FROM 'string'
                OR NOT coalesce(item ->> 'backend' ~ '^[a-z][a-z0-9_]*$', FALSE)
                OR item ->> 'backend' ~ '__' THEN
                RETURN FALSE;
        END IF;
    IF item ? 'source' AND (
        jsonb_typeof(item -> 'source') IS DISTINCT FROM 'string'
        OR item ->> 'source' = ''
        OR item ->> 'source' ~ '[[:space:][:cntrl:]",:]'
    ) THEN
        RETURN FALSE;
    END IF;
    IF item ? 'coverage' AND item ->> 'coverage' IS DISTINCT FROM 'synced' THEN
        RETURN FALSE;
    END IF;
    IF item ->> 'reference' IS NOT NULL AND (jsonb_typeof(item -> 'reference') <> 'string' OR item ->> 'reference' = '') THEN
        RETURN FALSE;
    END IF;
END LOOP;
    RETURN TRUE;
END;
$function$;

-- +goose StatementEnd
COMMENT ON FUNCTION data_proxy.valid_backends(jsonb) IS
'Validate ordered read backend definitions
Validate the closed, ordered read backend list independently of ingestion source settings and registry availability.';

REVOKE ALL ON FUNCTION data_proxy.valid_backends(jsonb) FROM public;

-- +goose ENVSUB ON
GRANT EXECUTE ON FUNCTION data_proxy.valid_backends(jsonb) TO "${AUTH_USER_ROLE}";

-- +goose ENVSUB OFF
ALTER TABLE data_proxy.meta
    -- Goose rolls back the entire migration if this statement fails.
    -- squawk-ignore prefer-robust-stmts
    ADD COLUMN backends jsonb NOT NULL
    DEFAULT '[{"backend":"duckdb","source":"ducklake","coverage":"synced"}]' CHECK (
        data_proxy.valid_backends(backends)
    ),
    -- The hard cut converts this metadata before removing its old representation.
    -- squawk-ignore ban-drop-column,prefer-robust-stmts
    DROP COLUMN view,
    -- The hard cut converts this metadata before removing its old representation.
    -- squawk-ignore ban-drop-column,prefer-robust-stmts
    DROP COLUMN max_rows,
    -- The hard cut converts this metadata before removing its old representation.
    -- squawk-ignore ban-drop-column,prefer-robust-stmts
    DROP COLUMN fallbacks;

-- Existing rows need the transition default. Publishers must supply backends after this hard cut.
-- squawk-ignore ban-drop-default
ALTER TABLE data_proxy.meta
    -- Publishers supply this value after the transition or rollback.
    -- squawk-ignore ban-drop-default,prefer-robust-stmts
    ALTER COLUMN backends DROP DEFAULT;

ALTER TABLE data_proxy.meta
    -- Goose rolls back the entire migration if this statement fails.
    -- squawk-ignore prefer-robust-stmts
    ADD COLUMN settings jsonb NOT NULL DEFAULT '{}';

UPDATE
    data_proxy.meta
SET
    settings = jsonb_build_object('data_path', data_path);

ALTER TABLE data_proxy.meta
    -- The hard cut converts this metadata before removing its old representation.
    -- squawk-ignore ban-drop-column,prefer-robust-stmts
    DROP COLUMN data_path;

COMMENT ON COLUMN data_proxy.meta.settings IS
'Opaque owner-published backend settings
The core never interprets their contents.';

COMMENT ON COLUMN data_proxy.meta.backends IS
'Ordered backend definitions and owner-published source references
Ordered read backend definitions, including owner-published source references. Ingestion source configuration is separate.';

-- Convert persisted mapping labels without changing source column names or group membership.
UPDATE data_proxy.meta AS m
SET rls_mappings = coalesce((
    SELECT
        jsonb_agg(
            (items.entry - 'ut')
            || jsonb_build_object('attr', items.entry -> 'ut')
            ORDER BY items.position
        )
    FROM jsonb_array_elements(m.rls_mappings) WITH ORDINALITY AS items (entry, position)
), '[]'::jsonb);

-- +goose StatementBegin
CREATE FUNCTION access.policy(
    p_schema text, p_scope text, p_subject text, p_mappings jsonb
)
    RETURNS jsonb
    LANGUAGE plpgsql
    STABLE
    SET search_path = pg_catalog, pg_temp
    AS $$
DECLARE
    v_policy jsonb;
BEGIN
    IF rbac.whole(p_schema) OR EXISTS (
        SELECT
        FROM
            access.policies p
        WHERE
            p.subject = p_subject AND access.covers(p.scope, p_scope) AND p.attribute = '*' AND p.value = '*') THEN
        v_policy := '{"all": true}';
    ELSE
        SELECT
            CASE WHEN count(*) > 0 THEN
                jsonb_build_object('any_of', jsonb_agg(g.rules ORDER BY g.key))
            END
        INTO
            v_policy
        FROM (
            SELECT
                r.key,
                jsonb_build_object('all_of', jsonb_agg(r.rule ORDER BY r.col, r.attr)) AS rules
            FROM (
                SELECT
                    m.key,
                    m.col,
                    m.attr,
                    jsonb_build_object('column', m.col, 'type', m.ty) || CASE WHEN a.units IS NOT NULL THEN
                        jsonb_build_object('values', a.units)
                    ELSE
                        '{}'
                    END || CASE WHEN a.intervals IS NOT NULL THEN
                        jsonb_build_object('intervals', a.intervals)
                    ELSE
                        '{}'
                    END AS rule,
(a.units IS NOT NULL
                        OR a.intervals IS NOT NULL) AS granted
                FROM (
                    SELECT
                        t.col,
                        t.attr,
                        t.ty,
                        coalesce(t.grp, - row_number() OVER (ORDER BY t.col, t.attr)::integer) AS key
                    FROM
                        jsonb_to_recordset(p_mappings) AS t(col text,
                            attr text,
                            ty text,
                            grp integer)) m
                CROSS JOIN LATERAL (
                    SELECT
                        array_agg(DISTINCT p.value) FILTER (WHERE p.value IS NOT NULL) AS units,
                        jsonb_agg(DISTINCT p.interval) FILTER (WHERE p.interval IS NOT NULL) AS intervals
                    FROM
                        access.policies p
                    WHERE
                        p.attribute = m.attr
                        AND p.subject = p_subject
                        AND access.covers(p.scope, p_scope)) a) r
            GROUP BY
                r.key
            HAVING
                bool_and(r.granted)) g;
    END IF;
    RETURN v_policy;
END
$$;

-- +goose StatementEnd
COMMENT ON FUNCTION access.policy(text, text, text, jsonb) IS
'Resolve structured row authorization for the current subject';

-- +goose ENVSUB ON
REVOKE ALL ON FUNCTION access.policy(text, text, text, jsonb) FROM public,
"${AUTH_USER_ROLE}";

-- +goose ENVSUB OFF
-- +goose StatementBegin
CREATE FUNCTION data_proxy.access(p_table regclass)
    RETURNS TABLE (
        source text,
        include jsonb,
        exclude jsonb,
        policy jsonb,
        backend text,
        reference text)
    LANGUAGE plpgsql
    STABLE
    SET search_path = pg_catalog,
    pg_temp
    AS $$
DECLARE
    all_rows CONSTANT jsonb := '[{"type":"all"}]';
    requested_schema text;
    requested_table text;
    table_metadata data_proxy.meta;
    row_policy jsonb;
    table_state jsonb;
    is_unpublished boolean;
    synced_selections jsonb := '[]';
    range_column text;
    bound_type text;
    merged_selections jsonb;
    configured_backends text[];
    backend_entry jsonb;
    source_name text;
    backend_name text;
    entry_selection jsonb;
    excluded_selections jsonb := '[]';
    source_reference text;
BEGIN
    -- Authorize the token and locate its published table.
    IF NOT rbac.can('read_api') THEN
        RAISE EXCEPTION 'The token lacks the read_api permission'
            USING ERRCODE = 'insufficient_privilege';
    END IF;
    SELECT
        n.nspname,
        c.relname
    INTO
        requested_schema,
        requested_table
    FROM
        pg_class c
        JOIN pg_namespace n ON n.oid = c.relnamespace
    WHERE
        c.oid = p_table;
    IF rbac.reaches(requested_schema) THEN
        SELECT
            *
        INTO
            table_metadata
        FROM
            data_proxy.meta m
        WHERE
            m.schema_name = requested_schema
            AND m.table_name = requested_table;
    END IF;
    IF table_metadata.table_name IS NULL THEN
        RAISE EXCEPTION 'The token has no access to this table'
            USING ERRCODE = 'insufficient_privilege';
    END IF;
    -- Verify that catalog options match the published backend list.
    SELECT
        string_to_array(o.option_value, ',')
    INTO
        configured_backends
    FROM
        pg_foreign_table t,
        LATERAL pg_options_to_table(t.ftoptions) o
WHERE
    t.ftrelid = p_table
        AND o.option_name = 'backends';
    IF configured_backends IS NULL OR configured_backends IS DISTINCT FROM (
        SELECT
            array_agg((e.value ->> 'backend') || CASE WHEN e.value ? 'source' THEN
            ':' ||(e.value ->> 'source')
        ELSE
            ''
        END ORDER BY e.ordinality)
        FROM
            jsonb_array_elements(table_metadata.backends)
            WITH ORDINALITY e) THEN
            RAISE EXCEPTION 'The backend definitions differ from the table options. Republish the table' USING ERRCODE = 'invalid_parameter_value';
END IF;
    -- Resolve authorization once, independently of source coverage.
    row_policy := access.policy(table_metadata.schema_name, table_metadata.scope_path, current_setting(table_metadata.claim_setting, TRUE), table_metadata.rls_mappings);
    IF row_policy IS NULL THEN
        RETURN;
    END IF;
    -- Read the synced selections without engine-specific routing.
    SELECT
        s.state
    INTO
        table_state
    FROM
        data_proxy.state s
    WHERE
        s.table_name = table_metadata.source_table;
    is_unpublished := NOT FOUND;
    IF is_unpublished THEN
        synced_selections := '[]';
    ELSIF jsonb_typeof(table_state -> 'partitions') IS DISTINCT FROM 'object' THEN
        synced_selections := all_rows;
    ELSE
        IF EXISTS (SELECT FROM jsonb_each(table_state -> 'partitions') p
            WHERE p.value -> 'selection' ->> 'type' IS NULL
                OR p.value -> 'selection' ->> 'type' NOT IN ('range', 'time_range', 'remainder')) THEN
            RAISE EXCEPTION 'Unknown partition selection'
                USING ERRCODE = 'invalid_parameter_value';
        END IF;
        SELECT coalesce(jsonb_agg(CASE WHEN p.value -> 'selection' ->> 'type' = 'remainder' THEN
            jsonb_build_object('type', 'remainder', 'column', p.value -> 'selection' ->> 'column',
                'start', p.value -> 'selection' ->> 'start', 'end', p.value -> 'selection' ->> 'end')
        ELSE
            jsonb_build_object('type', 'range', 'column', p.value -> 'selection' ->> 'column',
                'lower', p.value -> 'selection' ->> 'lower', 'upper', p.value -> 'selection' ->> 'upper')
        END ORDER BY p.key), '[]'::jsonb)
        INTO synced_selections
        FROM jsonb_each(table_state -> 'partitions') p;
    END IF;
    FOR range_column, bound_type IN
        SELECT a.attname, CASE a.atttypid
            WHEN 'date'::regtype THEN 'date'
            WHEN 'timestamp'::regtype THEN 'timestamp'
            WHEN 'timestamptz'::regtype THEN 'timestamptz'
            ELSE 'numeric'
        END
        FROM pg_attribute a
        WHERE a.attrelid = p_table AND a.attnum > 0 AND NOT a.attisdropped
            AND a.atttypid IN ('date'::regtype, 'timestamp'::regtype, 'timestamptz'::regtype,
                'int2'::regtype, 'int4'::regtype, 'int8'::regtype, 'numeric'::regtype)
            AND EXISTS (SELECT FROM jsonb_array_elements(synced_selections) s
                WHERE s ->> 'type' = 'range' AND s ->> 'column' = a.attname)
        ORDER BY a.attnum
    LOOP
        IF EXISTS (SELECT FROM jsonb_array_elements(synced_selections) s
            WHERE s ->> 'type' = 'range' AND s ->> 'column' = range_column
                AND (s ->> 'lower' IS NULL OR s ->> 'upper' IS NULL)) THEN
            RAISE EXCEPTION 'Synced range bounds must not be NULL'
                USING ERRCODE = 'invalid_parameter_value';
        END IF;
        CASE bound_type
        WHEN 'date' THEN
            SELECT coalesce(jsonb_agg(jsonb_build_object('type', 'range', 'column', range_column,
                'lower', to_jsonb(lower(r)) #>> '{}', 'upper', to_jsonb(upper(r)) #>> '{}')), '[]'::jsonb)
            INTO merged_selections
            FROM unnest((SELECT range_agg(daterange((s ->> 'lower')::date, (s ->> 'upper')::date, '[)'))
                FROM jsonb_array_elements(synced_selections) s
                WHERE s ->> 'type' = 'range' AND s ->> 'column' = range_column)) r;
        WHEN 'timestamp' THEN
            SELECT coalesce(jsonb_agg(jsonb_build_object('type', 'range', 'column', range_column,
                'lower', to_jsonb(lower(r)) #>> '{}', 'upper', to_jsonb(upper(r)) #>> '{}')), '[]'::jsonb)
            INTO merged_selections
            FROM unnest((SELECT range_agg(tsrange((s ->> 'lower')::timestamp, (s ->> 'upper')::timestamp, '[)'))
                FROM jsonb_array_elements(synced_selections) s
                WHERE s ->> 'type' = 'range' AND s ->> 'column' = range_column)) r;
        WHEN 'timestamptz' THEN
            SELECT coalesce(jsonb_agg(jsonb_build_object('type', 'range', 'column', range_column,
                'lower', to_jsonb(lower(r)) #>> '{}', 'upper', to_jsonb(upper(r)) #>> '{}')), '[]'::jsonb)
            INTO merged_selections
            FROM unnest((SELECT range_agg(tstzrange((s ->> 'lower')::timestamptz, (s ->> 'upper')::timestamptz, '[)'))
                FROM jsonb_array_elements(synced_selections) s
                WHERE s ->> 'type' = 'range' AND s ->> 'column' = range_column)) r;
        WHEN 'numeric' THEN
            SELECT coalesce(jsonb_agg(jsonb_build_object('type', 'range', 'column', range_column,
                'lower', to_jsonb(lower(r)) #>> '{}', 'upper', to_jsonb(upper(r)) #>> '{}')), '[]'::jsonb)
            INTO merged_selections
            FROM unnest((SELECT range_agg(numrange((s ->> 'lower')::numeric, (s ->> 'upper')::numeric, '[)'))
                FROM jsonb_array_elements(synced_selections) s
                WHERE s ->> 'type' = 'range' AND s ->> 'column' = range_column)) r;
        END CASE;
        SELECT coalesce(jsonb_agg(s ORDER BY i), '[]'::jsonb) || merged_selections
        INTO synced_selections
        FROM jsonb_array_elements(synced_selections) WITH ORDINALITY t(s, i)
        WHERE NOT (s ->> 'type' = 'range' AND s ->> 'column' = range_column);
    END LOOP;
    -- Yield disjoint selections in configured priority order.
    FOR backend_entry IN
    SELECT
        value
    FROM
        jsonb_array_elements(table_metadata.backends)
        LOOP
            backend_name := backend_entry ->> 'backend';
            source_name := coalesce(backend_entry ->> 'source', backend_name);
            source_reference := coalesce(backend_entry ->> 'reference', table_metadata.source_table);
            entry_selection := CASE WHEN backend_entry ->> 'coverage' = 'synced' THEN
                synced_selections
            ELSE
                all_rows
            END;
            IF entry_selection <> '[]' THEN
                RETURN QUERY
                SELECT
                    source_name,
                    entry_selection,
                    excluded_selections,
                    row_policy,
                    backend_name,
                    source_reference;
                IF entry_selection = all_rows THEN
                    RETURN;
                END IF;
                excluded_selections := excluded_selections || entry_selection;
            END IF;
        END LOOP;
    IF excluded_selections = '[]' AND is_unpublished THEN
        RAISE EXCEPTION 'table % has no published data', table_metadata.source_table
            USING ERRCODE = 'PT404';
    END IF;
END
$$;

-- +goose StatementEnd
REVOKE ALL ON FUNCTION data_proxy.access(regclass) FROM public;

-- +goose StatementBegin
CREATE FUNCTION data_proxy.requests(regclass)
RETURNS TABLE (backend text, request jsonb)
LANGUAGE sql STABLE
SET search_path = pg_catalog, pg_temp
AS $requests$
WITH m AS MATERIALIZED (
    SELECT m.*
    FROM data_proxy.meta AS m
    INNER JOIN pg_namespace AS n ON m.schema_name = n.nspname
    INNER JOIN pg_class AS c
        ON n.oid = c.relnamespace AND m.table_name = c.relname
    WHERE c.oid = $1
)

SELECT
    a.backend,
    jsonb_build_object(
        'table', (
            SELECT jsonb_build_object(
                'schema', m.schema_name, 'name', m.table_name,
                'source', m.source_table, 'settings', m.settings
            ) FROM m
        ),
        'columns', (
            SELECT jsonb_agg(
                jsonb_build_object(
                    'name', p.attname,
                    'type', coalesce(
                        (
                            SELECT o.option_value
                            FROM pg_options_to_table(p.attfdwoptions) AS o
                            WHERE o.option_name = 'source_type'
                        ),
                        format_type(p.atttypid, p.atttypmod)
                    )
                ) ORDER BY p.attnum
            )
            FROM pg_attribute AS p
            WHERE p.attrelid = $1 AND p.attnum > 0 AND NOT p.attisdropped
        ),
        'policy', a.policy,
        'sources', jsonb_agg(
            jsonb_build_object(
                'name', a.source, 'reference', a.reference,
                'include', a.include, 'exclude', a.exclude
            ) ORDER BY a.ordinality
        )
    ) AS request
FROM data_proxy.access($1) WITH ORDINALITY AS a
GROUP BY a.backend, a.policy
ORDER BY min(a.ordinality);
$requests$;
-- +goose StatementEnd
COMMENT ON FUNCTION data_proxy.requests(regclass) IS 'Build authorized backend requests with current published metadata';
REVOKE ALL ON FUNCTION data_proxy.requests(regclass) FROM public;


COMMENT ON FUNCTION data_proxy.access(regclass) IS
'Authorize the token and select disjoint source coverage
Check the token and return the execution-time policy, backend, source, disjoint selections. Only the extension owner calls this function.';

-- +goose StatementBegin
CREATE FUNCTION data_proxy.publish(p_schema text, p_table text, definition jsonb)
    RETURNS void
    LANGUAGE plpgsql
    SET search_path = pg_catalog, pg_temp
    AS $function$
DECLARE
    item jsonb;
    declarations text[] := '{}';
    entries text[] := '{}';
    names text[] := '{}';
    column_type regtype;
    relation_kind "char";
    wrapper_name text;
    key_option text := '';
BEGIN
    IF definition ? 'settings' AND jsonb_typeof(definition -> 'settings') IS DISTINCT FROM 'object' THEN
        RAISE EXCEPTION 'Publication settings must be an object'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    IF jsonb_typeof(definition -> 'columns') IS DISTINCT FROM 'array' OR jsonb_array_length(definition -> 'columns') = 0 OR jsonb_typeof(definition -> 'backends') IS DISTINCT FROM 'array' OR jsonb_array_length(definition -> 'backends') = 0 THEN
        RAISE EXCEPTION 'Publication requires columns and backends'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    FOR item IN
    SELECT
        value
    FROM
        jsonb_array_elements(definition -> 'columns')
        LOOP
            column_type := to_regtype(item ->> 'type');
            IF column_type IS NULL OR nullif(item ->> 'name', '') IS NULL OR nullif(item ->> 'source_type', '') IS NULL THEN
                RAISE EXCEPTION 'Invalid publication column'
                    USING ERRCODE = 'invalid_parameter_value';
            END IF;
            declarations := array_append(declarations, format('%I %s OPTIONS (source_type %L)', item ->> 'name', format_type(column_type, NULL), item ->> 'source_type'));
            names := array_append(names, item ->> 'name');
        END LOOP;
    IF NOT data_proxy.valid_backends(definition -> 'backends') THEN
        RAISE EXCEPTION 'Invalid publication backend'
            USING ERRCODE = 'invalid_parameter_value';
    END IF;
    FOR item IN
    SELECT
        value
    FROM
        jsonb_array_elements(definition -> 'backends')
        LOOP
            entries := array_append(entries,(item ->> 'backend') || CASE WHEN item ? 'source' THEN
        ':' ||(item ->> 'source')
    ELSE
        ''
    END);
        END LOOP;
    IF definition ->> 'unique_key' IS NOT NULL THEN
        IF NOT ((definition ->> 'unique_key') = ANY (names)) THEN
            RAISE EXCEPTION 'Publication unique_key must name a column'
                USING ERRCODE = 'invalid_parameter_value';
        END IF;
        key_option := format(', unique_key %L', definition ->> 'unique_key');
    END IF;
    SELECT
        c.relkind,
        w.fdwname
    INTO
        relation_kind,
        wrapper_name
    FROM
        pg_class c
        JOIN pg_namespace n ON n.oid = c.relnamespace
        LEFT JOIN pg_foreign_table t ON t.ftrelid = c.oid
        LEFT JOIN pg_foreign_server s ON s.oid = t.ftserver
        LEFT JOIN pg_foreign_data_wrapper w ON w.oid = s.srvfdw
    WHERE
        n.nspname = p_schema
        AND c.relname = p_table;
    IF relation_kind IS NOT NULL AND (relation_kind <> 'f' OR wrapper_name IS DISTINCT FROM 'pg_data_proxy') THEN
        RAISE EXCEPTION 'Publication cannot replace an unmanaged relation'
            USING ERRCODE = 'wrong_object_type';
    END IF;

    CREATE SERVER IF NOT EXISTS data_proxy FOREIGN DATA WRAPPER pg_data_proxy;
    EXECUTE format('DROP FOREIGN TABLE IF EXISTS %I.%I', p_schema, p_table);
    EXECUTE format('CREATE FOREIGN TABLE %I.%I (%s) SERVER data_proxy OPTIONS (backends %L%s, rows ''1000'')', p_schema, p_table, array_to_string(declarations, ', '), array_to_string(entries, ','), key_option);
INSERT INTO data_proxy.meta(schema_name, table_name, source_table, scope_path, claim_setting, settings, column_names, rls_mappings, backends)
    VALUES (p_schema, p_table, definition ->> 'source', definition ->> 'scope', definition ->> 'claim', coalesce(definition -> 'settings', '{}'::jsonb), names, definition -> 'rls', definition -> 'backends')
ON CONFLICT (schema_name, table_name)
    DO UPDATE SET
        source_table = excluded.source_table,
        scope_path = excluded.scope_path,
        claim_setting = excluded.claim_setting,
        settings = excluded.settings,
        column_names = excluded.column_names,
        rls_mappings = excluded.rls_mappings,
        backends = excluded.backends;
    IF definition ->> 'signature' IS NOT NULL THEN
        EXECUTE format('COMMENT ON FOREIGN TABLE %I.%I IS %L', p_schema, p_table, definition ->> 'signature');
    END IF;
-- +goose ENVSUB ON
    EXECUTE format('GRANT SELECT ON %I.%I TO %I', p_schema, p_table, '${AUTH_USER_ROLE}');
-- +goose ENVSUB OFF
END;
$function$;

-- +goose StatementEnd
REVOKE ALL ON FUNCTION data_proxy.publish(text, text, jsonb) FROM public;

COMMENT ON FUNCTION data_proxy.publish(text, text, jsonb) IS
'Atomically publish a foreign table and its serving metadata
Publish an owner-controlled backend foreign table, metadata and request-role grant atomically. Reject native tables and invalid declarations.';

-- +goose Down

UPDATE data_proxy.meta AS m
SET rls_mappings = coalesce((
    SELECT
        jsonb_agg(
            (items.entry - 'attr')
            || jsonb_build_object('ut', items.entry -> 'attr')
            ORDER BY items.position
        )
    FROM jsonb_array_elements(m.rls_mappings) WITH ORDINALITY AS items (entry, position)
), '[]'::jsonb);

ALTER TABLE data_proxy.meta
    -- Goose rolls back the entire migration if this statement fails.
    -- squawk-ignore prefer-robust-stmts
    ADD COLUMN data_path text;

COMMENT ON COLUMN data_proxy.meta.data_path IS
'Owner-published catalog data path';

UPDATE
    data_proxy.meta
SET
    data_path = settings ->> 'data_path';

ALTER TABLE data_proxy.meta
    -- The hard cut converts this metadata before removing its old representation.
    -- squawk-ignore ban-drop-column,prefer-robust-stmts
    DROP COLUMN settings;

-- Rollback removes a branch-owned function or restores its previous name.
-- squawk-ignore ban-drop-function
DROP FUNCTION data_proxy.publish(text, text, jsonb);

-- Rollback removes a branch-owned function or restores its previous name.
-- squawk-ignore ban-drop-function
DROP FUNCTION data_proxy.access(regclass);

-- Rollback removes policy facts after removing their only serving caller.
-- squawk-ignore ban-drop-function
DROP FUNCTION access.policy(text, text, text, jsonb);

ALTER TABLE data_proxy.meta
    -- Goose rolls back the entire migration if this statement fails.
    -- squawk-ignore prefer-robust-stmts
    ADD COLUMN view text NOT NULL DEFAULT '',
    -- Goose rolls back the entire migration if this statement fails.
    -- squawk-ignore prefer-robust-stmts
    ADD COLUMN max_rows bigint NOT NULL DEFAULT 1000,
    -- Goose rolls back the entire migration if this statement fails.
    -- squawk-ignore prefer-robust-stmts
    ADD COLUMN fallbacks jsonb NOT NULL DEFAULT '[]';

UPDATE
    data_proxy.meta
SET
    view = 'dl_' || schema_name || '_' || table_name,
    fallbacks = (
        SELECT coalesce(jsonb_agg(jsonb_build_object('name', e ->> 'source')), '[]')
        FROM
            jsonb_array_elements(backends) AS e
        WHERE
            e ->> 'source' <> 'ducklake');

COMMENT ON COLUMN data_proxy.meta.view IS
'Legacy serving view name';

COMMENT ON COLUMN data_proxy.meta.max_rows IS
'Legacy API row limit';

COMMENT ON COLUMN data_proxy.meta.fallbacks IS
'Legacy fallback source definitions';

ALTER TABLE data_proxy.meta
    -- The hard cut converts this metadata before removing its old representation.
    -- squawk-ignore ban-drop-column,prefer-robust-stmts
    DROP COLUMN backends;

-- Rollback removes a branch-owned function or restores its previous name.
-- squawk-ignore ban-drop-function
DROP FUNCTION data_proxy.valid_backends(jsonb);
