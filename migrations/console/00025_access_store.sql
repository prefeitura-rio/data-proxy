-- +goose Up
-- Create centralized access grants and audit storage, then copy usable grants from
-- per-schema tables. Refuse rollback after grant changes.

-- noqa: disable=CP02,LT05

CREATE SCHEMA IF NOT EXISTS access;

CREATE TABLE access.policy (
    subject text NOT NULL CHECK (subject <> ''),
    scope ltree NOT NULL CHECK (nlevel(scope) <= 3),
    unit_type text NOT NULL CHECK (unit_type <> ''),
    unit_id text CHECK (unit_id <> ''),
    range jsonb,
    UNIQUE (subject, scope, unit_type, unit_id)
);

CREATE INDEX policy_scope ON access.policy USING gist (scope);

CREATE TABLE access.log (
    subject text NOT NULL,
    scope ltree NOT NULL,
    unit_type text NOT NULL,
    unit_id text,
    action text NOT NULL,
    changed_at timestamptz NOT NULL DEFAULT now(),
    range jsonb
);

CREATE INDEX log_changed_at ON access.log (changed_at);

COMMENT ON TABLE access.policy IS
'The grants of every project: the units that a subject may read, in a scope.';
COMMENT ON TABLE access.log IS
'The audit trail of the grants. A trigger writes it, and only prune_log removes rows.';
-- +goose StatementBegin
DO $copy$
DECLARE
    v_schema record;
BEGIN
    FOR v_schema IN
        SELECT s.name, s.project, s.short_name
        FROM config.schemas AS s
        WHERE to_regclass(format('%I.access_policy', s.name)) IS NOT NULL
    LOOP
        EXECUTE format(
            'INSERT INTO access.policy (subject, scope, unit_type, unit_id) '
            || 'SELECT subject, text2ltree(%L), unit_type, unit_id FROM %I.access_policy '
            || 'WHERE subject IS NOT NULL AND unit_type IS NOT NULL AND unit_id IS NOT NULL '
            || 'ON CONFLICT DO NOTHING',
            v_schema.project || '.' || v_schema.short_name, v_schema.name
        );
    END LOOP;
END
$copy$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION access.log_change()
RETURNS trigger
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
DECLARE
    changed access.policy := CASE WHEN TG_OP = 'INSERT' THEN NEW ELSE OLD END;
BEGIN
    INSERT INTO access.log (subject, scope, unit_type, unit_id, range, action)
    VALUES (changed.subject, changed.scope, changed.unit_type, changed.unit_id, changed.range, lower(TG_OP));
    RETURN NULL;
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION access.keep_log()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    IF coalesce(current_setting('access.pruning', TRUE), '') <> 'on' THEN
        RAISE EXCEPTION 'The access log only grows' USING ERRCODE = 'insufficient_privilege';
    END IF;
    RETURN old;
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE PROCEDURE access.prune_log(IN p_retention interval)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
BEGIN
    PERFORM set_config('access.pruning', 'on', TRUE);
    DELETE FROM access.log WHERE changed_at < now() - p_retention;
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION access.require_remote_apply()
RETURNS trigger
LANGUAGE plpgsql
AS $$
BEGIN
    PERFORM set_config('synchronous_commit', 'remote_apply', TRUE);
    RETURN NULL;
END
$$;
-- +goose StatementEnd

CREATE TRIGGER log_change AFTER INSERT OR UPDATE OR DELETE ON access.policy FOR EACH ROW EXECUTE FUNCTION access.log_change();
CREATE TRIGGER commit_remote_apply AFTER INSERT OR UPDATE OR DELETE ON access.policy FOR EACH STATEMENT EXECUTE FUNCTION access.require_remote_apply();
CREATE TRIGGER keep_log BEFORE UPDATE OR DELETE ON access.log FOR EACH ROW EXECUTE FUNCTION access.keep_log();
ALTER TABLE access.policy ENABLE ROW LEVEL SECURITY;
ALTER TABLE access.log ENABLE ROW LEVEL SECURITY;
-- noqa: disable=RF05
-- +goose ENVSUB ON
GRANT USAGE ON SCHEMA access TO "${AUTH_USER_ROLE}";
GRANT SELECT, INSERT, UPDATE, DELETE ON access.policy TO "${AUTH_USER_ROLE}";
GRANT SELECT ON access.log TO "${AUTH_USER_ROLE}";
-- +goose ENVSUB OFF
-- noqa: enable=RF05

DROP PROCEDURE data_proxy.prune_access_log(interval, text);
-- noqa: disable=RF05
-- +goose ENVSUB ON
REVOKE ALL ON FUNCTION access.log_change() FROM PUBLIC, "${AUTH_USER_ROLE}", "${AUTH_ANON_ROLE}";

REVOKE ALL ON FUNCTION access.keep_log() FROM PUBLIC, "${AUTH_USER_ROLE}", "${AUTH_ANON_ROLE}";

REVOKE ALL ON PROCEDURE access.prune_log(IN p_retention interval) FROM PUBLIC, "${AUTH_USER_ROLE}", "${AUTH_ANON_ROLE}";

REVOKE ALL ON FUNCTION access.require_remote_apply() FROM PUBLIC, "${AUTH_USER_ROLE}", "${AUTH_ANON_ROLE}";

-- +goose ENVSUB OFF
-- noqa: enable=RF05

-- +goose Down
-- +goose StatementBegin
DO $$
BEGIN
    IF EXISTS (SELECT FROM access.log)
        OR EXISTS (SELECT FROM access.policy WHERE range IS NOT NULL) THEN
        RAISE EXCEPTION 'Grant changes or range history prevent this downgrade' USING ERRCODE = 'check_violation';
    END IF;
END
$$;
-- +goose StatementEnd

DROP TABLE access.policy;
DROP TABLE access.log;
DROP FUNCTION access.log_change();
DROP FUNCTION access.keep_log();
DROP PROCEDURE access.prune_log(IN p_retention interval);
DROP FUNCTION access.require_remote_apply();

-- +goose StatementBegin
CREATE OR REPLACE PROCEDURE data_proxy.prune_access_log(IN p_retention interval, IN p_schema_name text DEFAULT NULL::text)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'data_proxy', 'pg_temp'
AS $$
DECLARE
    target_schema text;
BEGIN
    IF p_schema_name IS NULL THEN
        RAISE EXCEPTION 'schema name is required';
    END IF;

    target_schema := p_schema_name;
    EXECUTE format(
        'DELETE FROM %I.access_log WHERE changed_at < now() - $1',
        target_schema
    ) USING p_retention;
END;
$$;
-- +goose StatementEnd
-- noqa: disable=RF05
-- +goose ENVSUB ON
REVOKE ALL ON PROCEDURE data_proxy.prune_access_log(IN p_retention interval, IN p_schema_name text) FROM PUBLIC, "${AUTH_USER_ROLE}", "${AUTH_ANON_ROLE}";

-- +goose ENVSUB OFF
-- noqa: enable=RF05

DROP SCHEMA access;
