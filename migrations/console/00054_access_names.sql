-- +goose Up
-- Name access objects by their responsibility and canonicalize range grants.
ALTER TABLE access.policy
    -- The same transaction replaces the validation constraint.
    -- squawk-ignore ban-drop-constraint,prefer-robust-stmts
    DROP CONSTRAINT policy_range_valid;

DROP TRIGGER normalize_range ON access.policy;

-- 1. Merge: keep one row of each group of equal canonical ranges. The first inserted row stays.
CREATE TEMPORARY TABLE canonical_range ON COMMIT DROP AS
SELECT
    ctid AS row_id,
    subject,
    scope,
    unit_type,
    CASE WHEN range ->> 'type' = 'number' THEN
        (range - 'lower' - 'upper') || CASE WHEN range ->> 'lower' IS NULL THEN
            '{}'::jsonb
        ELSE
            jsonb_build_object('lower', trim_scale((range ->> 'lower')::numeric)::text)
        END || CASE WHEN range ->> 'upper' IS NULL THEN
            '{}'::jsonb
        ELSE
            jsonb_build_object('upper', trim_scale((range ->> 'upper')::numeric)::text)
        END
    ELSE
        range
    END AS canonical
FROM
    access.policy
WHERE
    range IS NOT NULL;

DELETE FROM access.policy AS p USING (
    SELECT
        row_id,
        row_number()
            OVER (PARTITION BY subject, scope, unit_type, canonical ORDER BY row_id)
            AS position
    FROM
        canonical_range) AS ranked
WHERE
    p.ctid = ranked.row_id
    AND ranked.position > 1;

-- 2. Store the canonical form.
UPDATE
    access.policy AS p
SET
    range = c.canonical
FROM
    canonical_range AS c
WHERE
    p.ctid = c.row_id
    AND p.range IS DISTINCT FROM c.canonical;

-- 3. Rename.

-- The same release updates callers while PostgreSQL preserves table identity.
-- squawk-ignore prefer-robust-stmts,renaming-table
ALTER TABLE access.policy RENAME TO policies;

-- squawk-ignore renaming-column,prefer-robust-stmts
ALTER TABLE access.policies RENAME COLUMN unit_type TO attribute;
-- squawk-ignore renaming-column,prefer-robust-stmts
ALTER TABLE access.policies RENAME COLUMN unit_id TO value;
-- squawk-ignore renaming-column,prefer-robust-stmts
ALTER TABLE access.policies RENAME COLUMN range TO interval;
ALTER TABLE access.policies
    -- squawk-ignore renaming-object,prefer-robust-stmts
    RENAME CONSTRAINT policy_unit_type_check
    TO policies_attribute_check;
ALTER TABLE access.policies
    -- squawk-ignore renaming-object,prefer-robust-stmts
    RENAME CONSTRAINT policy_unit_id_check
    TO policies_value_check;
-- squawk-ignore renaming-object,prefer-robust-stmts
ALTER FUNCTION access.normalize_range() RENAME TO normalize_interval;

ALTER INDEX access.policy_range_key
-- The same release updates callers while PostgreSQL preserves object identity.
-- squawk-ignore renaming-object,prefer-robust-stmts
RENAME TO policies_interval_key;

ALTER INDEX access.policy_scope
-- The same release updates callers while PostgreSQL preserves object identity.
-- squawk-ignore renaming-object,prefer-robust-stmts
RENAME TO policies_scope;

ALTER INDEX access.policy_subject_scope_unit_type_unit_id_key
-- The same release updates callers while PostgreSQL preserves object identity.
-- squawk-ignore renaming-object,prefer-robust-stmts
RENAME TO policies_subject_scope_attribute_value_key;

-- The same release updates callers while PostgreSQL preserves table identity.
-- squawk-ignore prefer-robust-stmts,renaming-table
ALTER TABLE access.log RENAME TO audit;

-- squawk-ignore renaming-column,prefer-robust-stmts
ALTER TABLE access.audit RENAME COLUMN unit_type TO attribute;
-- squawk-ignore renaming-column,prefer-robust-stmts
ALTER TABLE access.audit RENAME COLUMN unit_id TO value;
-- squawk-ignore renaming-column,prefer-robust-stmts
ALTER TABLE access.audit RENAME COLUMN range TO interval;

ALTER INDEX access.log_changed_at
-- The same release updates callers while PostgreSQL preserves object identity.
-- squawk-ignore renaming-object,prefer-robust-stmts
RENAME TO audit_changed_at;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION data_proxy.in_reach(ltree) SET SCHEMA access;

-- The same release updates callers while PostgreSQL preserves object identity.
-- squawk-ignore renaming-object,prefer-robust-stmts
ALTER FUNCTION access.in_reach(ltree) RENAME TO reaches;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION data_proxy.covers(ltree, text) SET SCHEMA access;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION data_proxy.checked_range(jsonb) SET SCHEMA access;

-- The same release updates callers while PostgreSQL preserves object identity.
-- squawk-ignore renaming-object,prefer-robust-stmts
ALTER FUNCTION access.checked_range(jsonb) RENAME TO validate_interval;

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION access.validate_interval(value jsonb)
    RETURNS jsonb
    LANGUAGE plpgsql
    IMMUTABLE STRICT
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    AS $function$
DECLARE
    kind text := value ->> 'type';
    bounds text := coalesce(value ->> 'bounds', '[]');
    endpoints text[] := ARRAY[value ->> 'lower', value ->> 'upper'];
    numbers numeric[] := ARRAY[NULL::numeric, NULL::numeric];
    endpoint text;
    digits integer;
    empty boolean;
    parsed jsonb;
    canonical text;
    clock text;
    temporal_kind text := CASE kind
    WHEN 'date' THEN
        'date'
    WHEN 'timestamp' THEN
        'timestamp without time zone'
    ELSE
        'timestamp with time zone'
    END;
BEGIN
    IF jsonb_typeof(value) IS DISTINCT FROM 'object' THEN
        RAISE EXCEPTION 'A interval needs a supported type, string bounds and at least one endpoint'
            USING ERRCODE = 'check_violation';
    END IF;
    IF kind IS NULL OR kind NOT IN ('number', 'date', 'timestamp', 'timestamptz') OR bounds NOT IN ('[]', '[)', '(]', '()') OR (endpoints[1] IS NULL AND endpoints[2] IS NULL) OR EXISTS (
    SELECT
    FROM
        jsonb_each(value) AS item
    WHERE
        item.key NOT IN ('type', 'lower', 'upper', 'bounds') OR jsonb_typeof(item.value)
        NOT IN ('string', 'null')) OR (value ? 'bounds' AND jsonb_typeof(value -> 'bounds') <> 'string') THEN
        RAISE EXCEPTION 'A interval needs a supported type, string bounds and at least one endpoint'
            USING ERRCODE = 'check_violation';
    END IF;

    FOR position IN 1..2 LOOP
        endpoint := endpoints[position];
        CONTINUE
        WHEN endpoint IS NULL;
        CASE kind
        WHEN 'number' THEN
            IF length(endpoint) > 128 THEN
                RAISE EXCEPTION 'Numeric interval endpoints must be finite and fit 38 decimal digits'
                    USING ERRCODE = 'check_violation';
                END IF;
        numbers[position] := endpoint::numeric;
        digits := length(ltrim(split_part(abs(numbers[position])::text, '.', 1), '0'));
        IF numbers[position] IN ('NaN'::numeric, 'Infinity'::numeric, '-Infinity'::numeric) OR digits + scale(trim_scale(numbers[position])) > 38 THEN
            RAISE EXCEPTION 'Numeric interval endpoints must be finite and fit 38 decimal digits'
                USING ERRCODE = 'check_violation';
        END IF;
    ELSE
        parsed := jsonb_path_query_first(to_jsonb(endpoint), '$.datetime() ? (@.type() == $kind)', jsonb_build_object('kind', temporal_kind));
        IF parsed IS NULL THEN
            RAISE EXCEPTION 'Use an ISO endpoint of type % with an explicit offset only for timestamptz', kind
                USING ERRCODE = 'check_violation';
        END IF;
        canonical := parsed #>> '{}';
        IF kind = 'date' THEN
            IF length(endpoint) <> 10 OR endpoint <> canonical OR NOT isfinite(canonical::date) THEN
                RAISE EXCEPTION 'Date endpoints must use YYYY-MM-DD'
                    USING ERRCODE = 'check_violation';
            END IF;
        ELSE
            clock := CASE WHEN kind <> 'timestamptz' THEN
                endpoint
            WHEN
            RIGHT (endpoint,
                1) = 'Z' THEN
                LEFT (endpoint,
                    -1)
            ELSE
                LEFT (endpoint,
                    -6)
            END;
            canonical := CASE WHEN kind = 'timestamptz' THEN
                LEFT (canonical,
                    -6)
            ELSE
                canonical
            END;
            IF strpos(clock, '.') > 0 THEN
                IF
                    RIGHT (clock,
                    1) = '.' THEN
                    RAISE EXCEPTION 'Timestamp fractions need at least one digit'
                        USING ERRCODE = 'check_violation';
                END IF;
                clock := rtrim(rtrim(clock, '0'), '.');
            END IF;
            IF substring(canonical FROM 11 FOR 1) <> 'T' OR replace(clock, ' ', 'T') <> canonical THEN
                RAISE EXCEPTION 'Use ISO timestamps with seconds and at most six fractional digits'
                    USING ERRCODE = 'check_violation';
            END IF;
        END IF;
        END CASE;
    END LOOP;

    CASE kind
    WHEN 'number' THEN
        empty := isempty(numrange(numbers[1], numbers[2], bounds));
    WHEN 'date' THEN
        empty := isempty(daterange(endpoints[1]::date, endpoints[2]::date, bounds));
    WHEN 'timestamp' THEN
        empty := isempty(tsrange(endpoints[1]::timestamp, endpoints[2]::timestamp, bounds));
    ELSE
        empty := isempty(tstzrange(endpoints[1]::timestamptz, endpoints[2]::timestamptz, bounds));
    END CASE;
    IF empty THEN
        RAISE EXCEPTION 'A interval cannot be empty'
            USING ERRCODE = 'check_violation';
    END IF;
    IF kind = 'number' THEN
        RETURN jsonb_strip_nulls(value) || jsonb_build_object('bounds', bounds) || CASE WHEN numbers[1] IS NULL THEN
            '{}'::jsonb
        ELSE
            jsonb_build_object('lower', trim_scale(numbers[1])::text)
        END || CASE WHEN numbers[2] IS NULL THEN
            '{}'::jsonb
        ELSE
            jsonb_build_object('upper', trim_scale(numbers[2])::text)
        END;
    END IF;
    RETURN jsonb_strip_nulls(value) || jsonb_build_object('bounds', bounds);
EXCEPTION
    WHEN data_exception THEN
        RAISE EXCEPTION 'Invalid or reversed interval endpoints' USING ERRCODE = 'check_violation';
END
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION access.normalize_interval()
    RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $function$
BEGIN
    NEW.interval := access.validate_interval(NEW.interval);
    RETURN NEW;
END
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION access.log_change()
    RETURNS trigger
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $function$
DECLARE
    changed access.policies := CASE WHEN TG_OP = 'INSERT' THEN
        NEW
    ELSE
        OLD
    END;
BEGIN
    INSERT INTO access.audit(subject, scope, attribute, value, interval, action)
        VALUES (changed.subject, changed.scope, changed.attribute, changed.value, changed.interval, lower(TG_OP));
    RETURN NULL;
END
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE PROCEDURE access.prune_log(IN p_retention interval)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $procedure$
BEGIN
    PERFORM
        set_config('access.pruning', 'on', TRUE);
    DELETE FROM access.audit
    WHERE changed_at < now() - p_retention;
END
$procedure$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.scopes()
    RETURNS jsonb
    LANGUAGE plpgsql
    STABLE
    SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $function$
BEGIN
    IF EXISTS(
        SELECT
        FROM
            config.schemas s
        WHERE
            s.claim IS DISTINCT FROM 'preferred_username') THEN
    RETURN '{}'::jsonb;
END IF;
            RETURN(
                SELECT
                    coalesce(jsonb_object_agg(subject, digest), '{}'::jsonb)
                FROM(
                    SELECT
                        subject,
                        encode(sha256(convert_to(jsonb_agg(jsonb_build_array(scope::text, attribute, CASE WHEN interval IS NULL THEN
                                                jsonb_build_object('value', value)
                                            ELSE
                                                jsonb_build_object('interval', interval)
                                            END)
                                    ORDER BY scope::text COLLATE "C", attribute COLLATE "C", value COLLATE "C", interval::text COLLATE "C")::text, 'UTF8')), 'hex') AS digest
                    FROM
                        access.policies
                    GROUP BY
                        subject) AS digests);
END
$function$;

-- +goose StatementEnd
CREATE TRIGGER normalize_interval
    BEFORE INSERT OR UPDATE ON access.policies
    FOR EACH ROW
    EXECUTE FUNCTION access.normalize_interval();
COMMENT ON TRIGGER normalize_interval ON access.policies IS
'Validate and canonicalize typed interval grants before writes';

ALTER TABLE access.policies
    -- Configuration tables are small and require immediate validation.
    -- squawk-ignore constraint-missing-not-valid,prefer-robust-stmts
    ADD CONSTRAINT policies_interval_valid CHECK (
        interval IS NULL
        OR (attribute <> '*' AND interval = access.validate_interval(interval))
    );

-- +goose ENVSUB ON
REVOKE ALL ON FUNCTION access.validate_interval(jsonb) FROM public;

REVOKE ALL ON FUNCTION access.covers(ltree, text) FROM public, "${AUTH_USER_ROLE}";

GRANT EXECUTE ON FUNCTION access.reaches(ltree) TO "${AUTH_USER_ROLE}";

-- +goose ENVSUB OFF
-- +goose Down


DROP TRIGGER normalize_interval ON access.policies;

ALTER TABLE access.policies
    -- The same transaction replaces the validation constraint.
    -- squawk-ignore ban-drop-constraint,prefer-robust-stmts
    DROP CONSTRAINT policies_interval_valid;

-- squawk-ignore renaming-column,prefer-robust-stmts
ALTER TABLE access.policies RENAME COLUMN attribute TO unit_type;
-- squawk-ignore renaming-column,prefer-robust-stmts
ALTER TABLE access.policies RENAME COLUMN value TO unit_id;
-- squawk-ignore renaming-column,prefer-robust-stmts
ALTER TABLE access.policies RENAME COLUMN interval TO range;
ALTER TABLE access.policies
    -- squawk-ignore renaming-object,prefer-robust-stmts
    RENAME CONSTRAINT policies_attribute_check
    TO policy_unit_type_check;
ALTER TABLE access.policies
    -- squawk-ignore renaming-object,prefer-robust-stmts
    RENAME CONSTRAINT policies_value_check
    TO policy_unit_id_check;
-- squawk-ignore renaming-column,prefer-robust-stmts
ALTER TABLE access.audit RENAME COLUMN attribute TO unit_type;
-- squawk-ignore renaming-column,prefer-robust-stmts
ALTER TABLE access.audit RENAME COLUMN value TO unit_id;
-- squawk-ignore renaming-column,prefer-robust-stmts
ALTER TABLE access.audit RENAME COLUMN interval TO range;
-- squawk-ignore renaming-object,prefer-robust-stmts
ALTER FUNCTION access.normalize_interval() RENAME TO normalize_range;

-- The same release updates callers while PostgreSQL preserves table identity.
-- squawk-ignore prefer-robust-stmts,renaming-table
ALTER TABLE access.policies RENAME TO policy;

ALTER INDEX access.policies_interval_key
-- The same release updates callers while PostgreSQL preserves object identity.
-- squawk-ignore renaming-object,prefer-robust-stmts
RENAME TO policy_range_key;

ALTER INDEX access.policies_scope
-- The same release updates callers while PostgreSQL preserves object identity.
-- squawk-ignore renaming-object,prefer-robust-stmts
RENAME TO policy_scope;

ALTER INDEX access.policies_subject_scope_attribute_value_key
-- The same release updates callers while PostgreSQL preserves object identity.
-- squawk-ignore renaming-object,prefer-robust-stmts
RENAME TO policy_subject_scope_unit_type_unit_id_key;

-- The same release updates callers while PostgreSQL preserves table identity.
-- squawk-ignore prefer-robust-stmts,renaming-table
ALTER TABLE access.audit RENAME TO log;

ALTER INDEX access.audit_changed_at
-- The same release updates callers while PostgreSQL preserves object identity.
-- squawk-ignore renaming-object,prefer-robust-stmts
RENAME TO log_changed_at;

-- The same release updates callers while PostgreSQL preserves object identity.
-- squawk-ignore renaming-object,prefer-robust-stmts
ALTER FUNCTION access.reaches(ltree) RENAME TO in_reach;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION access.in_reach(ltree) SET SCHEMA data_proxy;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION access.covers(ltree, text) SET SCHEMA data_proxy;

-- +goose ENVSUB ON
GRANT EXECUTE ON FUNCTION data_proxy.covers(ltree, text) TO "${AUTH_USER_ROLE}";

-- +goose ENVSUB OFF

-- The same release updates callers while PostgreSQL preserves object identity.
-- squawk-ignore renaming-object,prefer-robust-stmts
ALTER FUNCTION access.validate_interval(jsonb) RENAME TO checked_range;

-- Move the existing object with its grants and dependent identities.
-- squawk-ignore ban-set-schema
ALTER FUNCTION access.checked_range(jsonb) SET SCHEMA data_proxy;

-- +goose ENVSUB ON
GRANT EXECUTE ON FUNCTION data_proxy.checked_range(jsonb) TO "${AUTH_USER_ROLE}";

-- +goose ENVSUB OFF
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.checked_range(value jsonb)
    RETURNS jsonb
    LANGUAGE plpgsql
    IMMUTABLE STRICT
    SET search_path TO 'pg_catalog', 'pg_temp'
    SET "TimeZone" TO 'UTC'
    AS $function$
DECLARE
    kind text := value ->> 'type';
    bounds text := coalesce(value ->> 'bounds', '[]');
    endpoints text[] := ARRAY[value ->> 'lower', value ->> 'upper'];
    numbers numeric[] := ARRAY[NULL::numeric, NULL::numeric];
    endpoint text;
    digits integer;
    empty boolean;
    parsed jsonb;
    canonical text;
    clock text;
    temporal_kind text := CASE kind
    WHEN 'date' THEN
        'date'
    WHEN 'timestamp' THEN
        'timestamp without time zone'
    ELSE
        'timestamp with time zone'
    END;
BEGIN
    IF jsonb_typeof(value) IS DISTINCT FROM 'object' THEN
        RAISE EXCEPTION 'A range needs a supported type, string bounds and at least one endpoint'
            USING ERRCODE = 'check_violation';
    END IF;
    IF kind IS NULL OR kind NOT IN ('number', 'date', 'timestamp', 'timestamptz') OR bounds NOT IN ('[]', '[)', '(]', '()') OR (endpoints[1] IS NULL AND endpoints[2] IS NULL) OR EXISTS (
    SELECT
    FROM
        jsonb_each(value) AS item
    WHERE
        item.key NOT IN ('type', 'lower', 'upper', 'bounds') OR jsonb_typeof(item.value)
        NOT IN ('string', 'null')) OR (value ? 'bounds' AND jsonb_typeof(value -> 'bounds') <> 'string') THEN
        RAISE EXCEPTION 'A range needs a supported type, string bounds and at least one endpoint'
            USING ERRCODE = 'check_violation';
    END IF;

    FOR position IN 1..2 LOOP
        endpoint := endpoints[position];
        CONTINUE
        WHEN endpoint IS NULL;
        CASE kind
        WHEN 'number' THEN
            IF length(endpoint) > 128 THEN
                RAISE EXCEPTION 'Numeric range endpoints must be finite and fit 38 decimal digits'
                    USING ERRCODE = 'check_violation';
                END IF;
        numbers[position] := endpoint::numeric;
        digits := length(ltrim(split_part(abs(numbers[position])::text, '.', 1), '0'));
        IF numbers[position] IN ('NaN'::numeric, 'Infinity'::numeric, '-Infinity'::numeric) OR digits + scale(trim_scale(numbers[position])) > 38 THEN
            RAISE EXCEPTION 'Numeric range endpoints must be finite and fit 38 decimal digits'
                USING ERRCODE = 'check_violation';
        END IF;
    ELSE
        parsed := jsonb_path_query_first(to_jsonb(endpoint), '$.datetime() ? (@.type() == $kind)', jsonb_build_object('kind', temporal_kind));
        IF parsed IS NULL THEN
            RAISE EXCEPTION 'Use an ISO endpoint of type % with an explicit offset only for timestamptz', kind
                USING ERRCODE = 'check_violation';
        END IF;
        canonical := parsed #>> '{}';
        IF kind = 'date' THEN
            IF length(endpoint) <> 10 OR endpoint <> canonical OR NOT isfinite(canonical::date) THEN
                RAISE EXCEPTION 'Date endpoints must use YYYY-MM-DD'
                    USING ERRCODE = 'check_violation';
            END IF;
        ELSE
            clock := CASE WHEN kind <> 'timestamptz' THEN
                endpoint
            WHEN
            RIGHT (endpoint,
                1) = 'Z' THEN
                LEFT (endpoint,
                    -1)
            ELSE
                LEFT (endpoint,
                    -6)
            END;
            canonical := CASE WHEN kind = 'timestamptz' THEN
                LEFT (canonical,
                    -6)
            ELSE
                canonical
            END;
            IF strpos(clock, '.') > 0 THEN
                IF
                    RIGHT (clock,
                    1) = '.' THEN
                    RAISE EXCEPTION 'Timestamp fractions need at least one digit'
                        USING ERRCODE = 'check_violation';
                END IF;
                clock := rtrim(rtrim(clock, '0'), '.');
            END IF;
            IF substring(canonical FROM 11 FOR 1) <> 'T' OR replace(clock, ' ', 'T') <> canonical THEN
                RAISE EXCEPTION 'Use ISO timestamps with seconds and at most six fractional digits'
                    USING ERRCODE = 'check_violation';
            END IF;
        END IF;
        END CASE;
    END LOOP;

    CASE kind
    WHEN 'number' THEN
        empty := isempty(numrange(numbers[1], numbers[2], bounds));
    WHEN 'date' THEN
        empty := isempty(daterange(endpoints[1]::date, endpoints[2]::date, bounds));
    WHEN 'timestamp' THEN
        empty := isempty(tsrange(endpoints[1]::timestamp, endpoints[2]::timestamp, bounds));
    ELSE
        empty := isempty(tstzrange(endpoints[1]::timestamptz, endpoints[2]::timestamptz, bounds));
    END CASE;
    IF empty THEN
        RAISE EXCEPTION 'A range cannot be empty'
            USING ERRCODE = 'check_violation';
    END IF;
    RETURN jsonb_strip_nulls(value) || jsonb_build_object('bounds', bounds);
EXCEPTION
    WHEN data_exception THEN
        RAISE EXCEPTION 'Invalid or reversed range endpoints' USING ERRCODE = 'check_violation';
END
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION access.normalize_range()
    RETURNS trigger
    LANGUAGE plpgsql
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $function$
BEGIN
    NEW.range := data_proxy.checked_range(NEW.range);
    RETURN NEW;
END
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION access.log_change()
    RETURNS trigger
    LANGUAGE plpgsql
    SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $function$
DECLARE
    changed access.policy := CASE WHEN TG_OP = 'INSERT' THEN
        NEW
    ELSE
        OLD
    END;
BEGIN
    INSERT INTO access.log(subject, scope, unit_type, unit_id, range, action)
        VALUES (changed.subject, changed.scope, changed.unit_type, changed.unit_id, changed.range, lower(TG_OP));
    RETURN NULL;
END
$function$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE PROCEDURE access.prune_log(IN p_retention interval)
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path TO 'pg_catalog', 'pg_temp'
AS $procedure$
BEGIN
    PERFORM
        set_config('access.pruning', 'on', TRUE);
    DELETE FROM access.log
    WHERE changed_at < now() - p_retention;
END
$procedure$;

-- +goose StatementEnd
-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.scopes()
    RETURNS jsonb
    LANGUAGE plpgsql
    STABLE
    SECURITY DEFINER
    SET search_path TO 'pg_catalog', 'pg_temp'
    AS $function$
BEGIN
    IF EXISTS(
        SELECT
        FROM
            config.schemas s
        WHERE
            s.claim IS DISTINCT FROM 'preferred_username') THEN
    RETURN '{}'::jsonb;
END IF;
            RETURN(
                SELECT
                    coalesce(jsonb_object_agg(subject, digest), '{}'::jsonb)
                FROM(
                    SELECT
                        subject,
                        encode(sha256(convert_to(jsonb_agg(jsonb_build_array(scope::text, unit_type, CASE WHEN RANGE IS NULL THEN
                                                jsonb_build_object('unit', unit_id)
                                            ELSE
                                                jsonb_build_object('range', RANGE)
                                            END)
                                    ORDER BY scope::text COLLATE "C", unit_type COLLATE "C", unit_id COLLATE "C", RANGE::text COLLATE "C")::text, 'UTF8')), 'hex') AS digest
                    FROM
                        access.policy
                    GROUP BY
                        subject) AS digests);
END
$function$;

-- +goose StatementEnd
CREATE TRIGGER normalize_range
    BEFORE INSERT OR UPDATE ON access.policy
    FOR EACH ROW
    EXECUTE FUNCTION access.normalize_range();
COMMENT ON TRIGGER normalize_range ON access.policy IS
'Validate typed range grants before writes';

ALTER TABLE access.policy
    -- Configuration tables are small and require immediate validation.
    -- squawk-ignore constraint-missing-not-valid
    ADD CONSTRAINT policy_range_valid CHECK (
        range IS NULL OR (unit_type <> '*' AND range = data_proxy.checked_range(range))
    );
