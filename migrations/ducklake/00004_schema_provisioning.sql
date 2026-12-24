-- +goose Up
CREATE SCHEMA provision;
REVOKE ALL ON SCHEMA provision FROM public;
COMMENT ON SCHEMA provision IS 'Owner-only catalog schema and reader role provisioning';

-- +goose StatementBegin
CREATE FUNCTION provision.create_reader(
    p_schema text, p_signer_login text, p_writer_role text
) RETURNS void
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $function$
DECLARE
    reader text := 'schema_' || p_schema;
BEGIN
    IF length(reader) > 63 THEN
        RAISE EXCEPTION 'The role name % is too long', reader;
    END IF;

    EXECUTE format('CREATE SCHEMA IF NOT EXISTS %I', p_schema);

    IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = reader) THEN
        EXECUTE format('CREATE ROLE %I NOLOGIN', reader);
    END IF;

    EXECUTE format('REVOKE ALL ON SCHEMA %I FROM PUBLIC', p_schema);
    EXECUTE format('GRANT USAGE ON SCHEMA %I TO %I', p_schema, reader);
    EXECUTE format('GRANT SELECT ON ALL TABLES IN SCHEMA %I TO %I', p_schema, reader);
    EXECUTE format(
        'ALTER DEFAULT PRIVILEGES FOR ROLE %I IN SCHEMA %I GRANT SELECT ON TABLES TO %I',
        p_writer_role, p_schema, reader
    );
    EXECUTE format('GRANT %I TO %I', reader, p_signer_login);
END
$function$;
-- +goose StatementEnd
REVOKE ALL ON FUNCTION provision.create_reader(text, text, text) FROM public;
COMMENT ON FUNCTION provision.create_reader(text, text, text) IS 'Create a metadata schema and isolated reader role with signer membership';

-- +goose StatementBegin
CREATE FUNCTION provision.drop_schema(p_schema text) RETURNS void
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $function$
DECLARE
    reader text := 'schema_' || p_schema;
BEGIN
    EXECUTE format('DROP SCHEMA IF EXISTS %I CASCADE', p_schema);
    IF to_regclass('signer.keys') IS NOT NULL THEN
        DELETE FROM signer.keys WHERE schema_name = p_schema;
    END IF;

    IF EXISTS (SELECT FROM pg_roles WHERE rolname = reader) THEN
        EXECUTE format('DROP OWNED BY %I', reader);
        EXECUTE format('DROP ROLE %I', reader);
    END IF;
END
$function$;
-- +goose StatementEnd
REVOKE ALL ON FUNCTION provision.drop_schema(text) FROM public;
COMMENT ON FUNCTION provision.drop_schema(text) IS 'Drop metadata schema before its reader role and remove its signer keys';

-- +goose Down
-- squawk-ignore ban-drop-function
DROP FUNCTION provision.drop_schema(text);
-- squawk-ignore ban-drop-function
DROP FUNCTION provision.create_reader(text, text, text);
DROP SCHEMA provision;
