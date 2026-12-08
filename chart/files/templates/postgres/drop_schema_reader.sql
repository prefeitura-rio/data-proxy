{# Drop the metadata reader role of one schema with its catalog grants. #}
{#
Run it after the metadata schema is gone.
Run it again without an error.
#}
DO $drop_reader$
DECLARE
    reader text := 'schema_' || {{ schema_name }};
BEGIN
    IF to_regclass('signer.keys') IS NOT NULL THEN
        DELETE FROM signer.keys WHERE schema_name = {{ schema_name }};
    END IF;

    IF EXISTS (SELECT FROM pg_roles WHERE rolname = reader) THEN
        EXECUTE format('DROP OWNED BY %I', reader);
        EXECUTE format('DROP ROLE %I', reader);
    END IF;
END
$drop_reader$
