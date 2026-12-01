-- +goose Up
-- noqa: disable=PRS,CP02
-- Makes console.config_history append only, as access.log is. A trigger refuses an
-- update and a delete of a row. Migration 21 renamed the schemas in the history before
-- this trigger existed, and its Down part runs after the Down part of this migration
-- drops the trigger. TRUNCATE has no row trigger, so a statement trigger refuses it on
-- the history and on access.log.

-- +goose StatementBegin
CREATE FUNCTION console.keep_history() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION 'The configuration history only grows' USING ERRCODE = 'insufficient_privilege';
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE FUNCTION console.refuse_truncate() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION '% only grows', TG_TABLE_NAME USING ERRCODE = 'insufficient_privilege';
END
$$;
-- +goose StatementEnd

REVOKE ALL ON FUNCTION console.keep_history(), console.refuse_truncate() FROM PUBLIC;

CREATE TRIGGER keep_history BEFORE UPDATE OR DELETE ON console.config_history
FOR EACH ROW EXECUTE FUNCTION console.keep_history();
CREATE TRIGGER keep_history_on_truncate BEFORE TRUNCATE ON console.config_history
FOR EACH STATEMENT EXECUTE FUNCTION console.refuse_truncate();
CREATE TRIGGER keep_log_on_truncate BEFORE TRUNCATE ON access.log
FOR EACH STATEMENT EXECUTE FUNCTION console.refuse_truncate();

-- +goose Down
-- noqa: disable=PRS,CP02
DROP TRIGGER keep_log_on_truncate ON access.log;
DROP TRIGGER keep_history_on_truncate ON console.config_history;
DROP TRIGGER keep_history ON console.config_history;
DROP FUNCTION console.refuse_truncate();
DROP FUNCTION console.keep_history();
