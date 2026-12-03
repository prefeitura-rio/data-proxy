-- +goose Up
-- Move row-rule management into private helpers and expose config.rules for authorized
-- reads and writes.

-- noqa: disable=CP02,LT05

ALTER FUNCTION console.rules() SET SCHEMA data_proxy;
ALTER FUNCTION console.replace_rls(table_name text, groups jsonb) SET SCHEMA data_proxy;
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.write_rls(table_name text, groups jsonb)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'console', 'pg_temp'
AS $$
DECLARE
    grp jsonb;
    condition jsonb;
    conditions jsonb;
    condition_count integer;
    place integer := 0;
    number integer := 0;
BEGIN
    IF jsonb_typeof(groups) IS DISTINCT FROM 'array' THEN
        RAISE EXCEPTION 'The rules must be a JSON array' USING ERRCODE = 'invalid_parameter_value';
    END IF;

    DELETE FROM config.rls AS r WHERE r.table_name = write_rls.table_name;

    FOR grp IN SELECT jsonb_array_elements(groups)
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

        FOR condition IN SELECT jsonb_array_elements(conditions)
        LOOP
            place := place + 1;

            INSERT INTO config.rls (table_name, column_name, unit_type, rule_group, sort_order)
            VALUES (
                write_rls.table_name,
                condition ->> 'column',
                condition ->> 'unit_type',
                CASE WHEN condition_count > 1 THEN number END,
                place
            );
        END LOOP;
    END LOOP;
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.rules()
RETURNS TABLE (table_name text, groups jsonb)
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'pg_catalog', 'console', 'pg_temp'
AS $$
BEGIN
    IF NOT rbac.can('read_config') THEN
        RAISE EXCEPTION 'The token lacks the read_config permission'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    RETURN QUERY
    SELECT w.table_name, jsonb_agg(w.grp ORDER BY w.sort_order)
    FROM data_proxy.groups() AS w
    WHERE data_proxy.mine_table(w.table_name)
    GROUP BY w.table_name;
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.replace_rls(table_name text, groups jsonb)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'console', 'pg_temp'
AS $$
BEGIN
    IF NOT (rbac.can('create_config') AND rbac.can('delete_config')) THEN
        RAISE EXCEPTION 'The token lacks the create_config and delete_config permissions'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    IF NOT data_proxy.mine_table(replace_rls.table_name) THEN
        RAISE EXCEPTION 'The table is not in a schema of the token'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    PERFORM data_proxy.write_rls(replace_rls.table_name, groups);
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION config.rules()
RETURNS TABLE ("table" text, groups jsonb) -- noqa: RF06
LANGUAGE sql
STABLE
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
    SELECT table_name, groups FROM data_proxy.rules()
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION config.rules("table" text, groups jsonb)
RETURNS void
LANGUAGE sql
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
    SELECT data_proxy.replace_rls($1, $2)
$$;
-- +goose StatementEnd

-- noqa: disable=RF05
-- +goose ENVSUB ON
REVOKE ALL ON FUNCTION config.rules() FROM PUBLIC, "${AUTH_USER_ROLE}", "${AUTH_ANON_ROLE}";
GRANT EXECUTE ON FUNCTION config.rules() TO "${AUTH_USER_ROLE}";

REVOKE ALL ON FUNCTION config.rules("table" text, groups jsonb) FROM PUBLIC, "${AUTH_USER_ROLE}", "${AUTH_ANON_ROLE}";
GRANT EXECUTE ON FUNCTION config.rules("table" text, groups jsonb) TO "${AUTH_USER_ROLE}";

-- +goose ENVSUB OFF
-- noqa: enable=RF05

-- +goose Down
DROP FUNCTION config.rules();
DROP FUNCTION config.rules("table" text, groups jsonb);
ALTER FUNCTION data_proxy.rules() SET SCHEMA console;
ALTER FUNCTION data_proxy.replace_rls(table_name text, groups jsonb) SET SCHEMA console;

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.write_rls(table_name text, groups jsonb)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'console', 'pg_temp'
AS $$
DECLARE
    grp jsonb;
    condition jsonb;
    place integer := 0;
    number integer := 0;
BEGIN
    IF jsonb_typeof(groups) <> 'array' THEN
        RAISE EXCEPTION 'The rules must be a JSON array' USING ERRCODE = 'invalid_parameter_value';
    END IF;

    DELETE FROM console.rls AS r WHERE r.table_name = write_rls.table_name;

    FOR grp IN SELECT jsonb_array_elements(groups)
    LOOP
        IF NOT grp ? 'conditions' AND grp ? 'column' THEN
            grp := jsonb_build_object('conditions', jsonb_build_array(grp));
        END IF;

        IF coalesce(jsonb_typeof(grp -> 'conditions'), '') <> 'array' THEN
            RAISE EXCEPTION 'A rule needs a list of one condition or more'
                USING ERRCODE = 'invalid_parameter_value';
        END IF;

        IF jsonb_array_length(grp -> 'conditions') < 1 THEN
            RAISE EXCEPTION 'A rule needs a list of one condition or more'
                USING ERRCODE = 'invalid_parameter_value';
        END IF;

        IF jsonb_array_length(grp -> 'conditions') > 1 THEN
            number := number + 1;
        END IF;

        FOR condition IN SELECT jsonb_array_elements(grp -> 'conditions')
        LOOP
            place := place + 1;

            INSERT INTO console.rls (table_name, column_name, unit_type, rule_group, sort_order)
            VALUES (
                write_rls.table_name,
                condition ->> 'column',
                condition ->> 'unit_type',
                CASE WHEN jsonb_array_length(grp -> 'conditions') > 1 THEN number END,
                place
            );
        END LOOP;
    END LOOP;
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION console.rules()
RETURNS TABLE (table_name text, groups jsonb)
LANGUAGE plpgsql
STABLE SECURITY DEFINER
SET search_path TO 'pg_catalog', 'console', 'pg_temp'
AS $$
BEGIN
    IF NOT rbac.can('read_config') THEN
        RAISE EXCEPTION 'The token lacks the read_config permission'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    RETURN QUERY
    SELECT w.table_name, jsonb_agg(w.grp ORDER BY w.sort_order)
    FROM data_proxy.groups() AS w
    WHERE console.mine_table(w.table_name)
    GROUP BY w.table_name;
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION console.replace_rls(table_name text, groups jsonb)
RETURNS void
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'console', 'pg_temp'
AS $$
BEGIN
    IF NOT (rbac.can('create_config') AND rbac.can('delete_config')) THEN
        RAISE EXCEPTION 'The token lacks the create_config and delete_config permissions'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    IF NOT console.mine_table(replace_rls.table_name) THEN
        RAISE EXCEPTION 'The table is not in a schema of the token'
            USING ERRCODE = 'insufficient_privilege';
    END IF;

    PERFORM data_proxy.write_rls(replace_rls.table_name, groups);
END
$$;
-- +goose StatementEnd
