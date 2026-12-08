{# Rename the catalog metadata schema, reader role and signer keys of a schema. #}
{#
Run it in the catalog database as the owner role.
It renames only what has the old name and has no new name, so it changes nothing when the new name exists.
The grants, the default privileges and the membership of the signer follow the rename.
Run it again without an error.
#}
DO $rename_reader$
BEGIN
    IF {{ old_schema_name }} <> {{ new_schema_name }} THEN
        IF to_regnamespace(quote_ident({{ old_schema_name }})) IS NOT NULL
            AND to_regnamespace(quote_ident({{ new_schema_name }})) IS NULL THEN
            EXECUTE format('ALTER SCHEMA %I RENAME TO %I', {{ old_schema_name }}, {{ new_schema_name }});
        END IF;

        IF EXISTS (SELECT FROM pg_roles WHERE rolname = 'schema_' || {{ old_schema_name }})
            AND NOT EXISTS (SELECT FROM pg_roles WHERE rolname = 'schema_' || {{ new_schema_name }}) THEN
            EXECUTE format('ALTER ROLE %I RENAME TO %I', 'schema_' || {{ old_schema_name }}, 'schema_' || {{ new_schema_name }});
        END IF;

        IF to_regclass('signer.keys') IS NOT NULL THEN
            UPDATE signer.keys SET schema_name = {{ new_schema_name }} WHERE schema_name = {{ old_schema_name }};
        END IF;
    END IF;
END
$rename_reader$
