-- +goose Up
-- Creates the baseline and anonymous roles, and the serving and signer logins with the passwords
-- of their Secrets. It runs before the console migrations, which grant to all four. CNPG cannot
-- own them, because it resets a managed role to the memberships that the chart lists, and the
-- memberships of these roles change with the rules and the schemas.

-- Goose fills ${...} only between ENVSUB ON and ENVSUB OFF. It turns a dollar sign there into
-- a plain one, so the function body stays outside and reads the values from settings of the
-- transaction. A name that is not set stops the run.
-- +goose ENVSUB ON
SELECT
    set_config('bootstrap.baseline_role', '${AUTH_USER_ROLE}', TRUE) AS baseline_role,
    set_config('bootstrap.anon_role', '${AUTH_ANON_ROLE}', TRUE) AS anon_role,
    set_config('bootstrap.serving_role', '${AUTH_SERVING_ROLE}', TRUE) AS serving_role,
    set_config(
        'bootstrap.serving_password', '${SERVING_PASSWORD}', TRUE
    ) AS serving_password,
    set_config('bootstrap.signer_role', '${AUTH_SIGNER_ROLE}', TRUE) AS signer_role,
    set_config(
        'bootstrap.signer_password', '${SIGNER_PASSWORD}', TRUE
    ) AS signer_password;
-- +goose ENVSUB OFF

-- +goose StatementBegin
DO $login_roles$
DECLARE
    login text;
BEGIN
    FOREACH login IN ARRAY ARRAY['baseline', 'anon'] LOOP
        IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = current_setting('bootstrap.' || login || '_role')) THEN
            EXECUTE format('CREATE ROLE %I NOLOGIN', current_setting('bootstrap.' || login || '_role'));
        END IF;
    END LOOP;
    FOREACH login IN ARRAY ARRAY['serving', 'signer'] LOOP
        IF NOT EXISTS (SELECT FROM pg_roles WHERE rolname = current_setting('bootstrap.' || login || '_role')) THEN
            EXECUTE format('CREATE ROLE %I', current_setting('bootstrap.' || login || '_role'));
        END IF;
        EXECUTE format(
            'ALTER ROLE %I LOGIN NOINHERIT PASSWORD %L',
            current_setting('bootstrap.' || login || '_role'), current_setting('bootstrap.' || login || '_password')
        );
    END LOOP;
END
$login_roles$;
-- +goose StatementEnd

-- +goose Down
SELECT 1;
