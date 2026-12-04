-- +goose Up
-- Parse and normalize typed range grants with PostgreSQL. Refuse rollback while
-- range grants or range history exist.

-- noqa: disable=CP02,LT05

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.checked_range(value jsonb)
RETURNS jsonb
LANGUAGE plpgsql
IMMUTABLE STRICT
SET search_path = pg_catalog, pg_temp
SET timezone = 'UTC'
AS $$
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
        WHEN 'date' THEN 'date'
        WHEN 'timestamp' THEN 'timestamp without time zone'
        ELSE 'timestamp with time zone'
    END;
BEGIN
    IF jsonb_typeof(value) IS DISTINCT FROM 'object' THEN
        RAISE EXCEPTION 'A range needs a supported type, string bounds and at least one endpoint'
            USING ERRCODE = 'check_violation';
    END IF;
    IF kind IS NULL OR kind NOT IN ('number', 'date', 'timestamp', 'timestamptz')
        OR bounds NOT IN ('[]', '[)', '(]', '()')
        OR (endpoints[1] IS NULL AND endpoints[2] IS NULL)
        OR EXISTS (
            SELECT FROM jsonb_each(value) AS item
            WHERE item.key NOT IN ('type', 'lower', 'upper', 'bounds')
                OR jsonb_typeof(item.value) NOT IN ('string', 'null')
        )
        OR (value ? 'bounds' AND jsonb_typeof(value -> 'bounds') <> 'string') THEN
        RAISE EXCEPTION 'A range needs a supported type, string bounds and at least one endpoint'
            USING ERRCODE = 'check_violation';
    END IF;

    FOR position IN 1..2 LOOP
        endpoint := endpoints[position];
        CONTINUE WHEN endpoint IS NULL;
        CASE kind
            WHEN 'number' THEN
                IF length(endpoint) > 128 THEN
                    RAISE EXCEPTION 'Numeric range endpoints must be finite and fit 38 decimal digits'
                        USING ERRCODE = 'check_violation';
                END IF;
                numbers[position] := endpoint::numeric;
                digits := length(ltrim(split_part(abs(numbers[position])::text, '.', 1), '0'));
                IF numbers[position] IN ('NaN'::numeric, 'Infinity'::numeric, '-Infinity'::numeric)
                    OR digits + scale(trim_scale(numbers[position])) > 38 THEN
                    RAISE EXCEPTION 'Numeric range endpoints must be finite and fit 38 decimal digits'
                        USING ERRCODE = 'check_violation';
                END IF;
            ELSE
                parsed := jsonb_path_query_first(
                    to_jsonb(endpoint), '$.datetime() ? (@.type() == $kind)',
                    jsonb_build_object('kind', temporal_kind)
                );
                IF parsed IS NULL THEN
                    RAISE EXCEPTION 'Use an ISO endpoint of type % with an explicit offset only for timestamptz', kind
                        USING ERRCODE = 'check_violation';
                END IF;
                canonical := parsed #>> '{}';
                IF kind = 'date' THEN
                    IF length(endpoint) <> 10 OR endpoint <> canonical OR NOT isfinite(canonical::date) THEN
                        RAISE EXCEPTION 'Date endpoints must use YYYY-MM-DD' USING ERRCODE = 'check_violation';
                    END IF;
                ELSE
                    clock := CASE
                        WHEN kind <> 'timestamptz' THEN endpoint
                        WHEN right(endpoint, 1) = 'Z' THEN left(endpoint, -1)
                        ELSE left(endpoint, -6)
                    END;
                    canonical := CASE WHEN kind = 'timestamptz' THEN left(canonical, -6) ELSE canonical END;
                    IF strpos(clock, '.') > 0 THEN
                        IF right(clock, 1) = '.' THEN
                            RAISE EXCEPTION 'Timestamp fractions need at least one digit' USING ERRCODE = 'check_violation';
                        END IF;
                        clock := rtrim(rtrim(clock, '0'), '.');
                    END IF;
                    IF substring(canonical FROM 11 FOR 1) <> 'T'
                        OR replace(clock, ' ', 'T') <> canonical THEN
                        RAISE EXCEPTION 'Use ISO timestamps with seconds and at most six fractional digits'
                            USING ERRCODE = 'check_violation';
                    END IF;
                END IF;
        END CASE;
    END LOOP;

    CASE kind
        WHEN 'number' THEN empty := isempty(numrange(numbers[1], numbers[2], bounds));
        WHEN 'date' THEN empty := isempty(daterange(endpoints[1]::date, endpoints[2]::date, bounds));
        WHEN 'timestamp' THEN empty := isempty(tsrange(endpoints[1]::timestamp, endpoints[2]::timestamp, bounds));
        ELSE empty := isempty(tstzrange(endpoints[1]::timestamptz, endpoints[2]::timestamptz, bounds));
    END CASE;
    IF empty THEN
        RAISE EXCEPTION 'A range cannot be empty' USING ERRCODE = 'check_violation';
    END IF;
    RETURN jsonb_strip_nulls(value) || jsonb_build_object('bounds', bounds);
EXCEPTION WHEN data_exception THEN
    RAISE EXCEPTION 'Invalid or reversed range endpoints' USING ERRCODE = 'check_violation';
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION access.normalize_range()
RETURNS trigger
LANGUAGE plpgsql
SET search_path TO 'pg_catalog', 'pg_temp'
AS $$
BEGIN
    NEW.range := data_proxy.checked_range(NEW.range);
    RETURN NEW;
END
$$;
-- +goose StatementEnd

ALTER TABLE access.policy ADD CONSTRAINT policy_value_kind
CHECK ((unit_id IS NOT NULL) <> (range IS NOT NULL));
ALTER TABLE access.policy ADD CONSTRAINT policy_range_valid
CHECK (range IS NULL OR (unit_type <> '*' AND range = data_proxy.checked_range(range)));
CREATE UNIQUE INDEX policy_range_key ON access.policy (subject, scope, unit_type, range)
WHERE range IS NOT NULL;
CREATE TRIGGER normalize_range BEFORE INSERT OR UPDATE ON access.policy FOR EACH ROW EXECUTE FUNCTION access.normalize_range();
-- noqa: disable=RF05
-- +goose ENVSUB ON
REVOKE ALL ON FUNCTION data_proxy.checked_range(value jsonb) FROM PUBLIC, "${AUTH_USER_ROLE}", "${AUTH_ANON_ROLE}";
GRANT EXECUTE ON FUNCTION data_proxy.checked_range(value jsonb) TO "${AUTH_USER_ROLE}";

REVOKE ALL ON FUNCTION access.normalize_range() FROM PUBLIC, "${AUTH_USER_ROLE}", "${AUTH_ANON_ROLE}";

-- +goose ENVSUB OFF
-- noqa: enable=RF05

-- +goose Down
-- +goose StatementBegin
DO $$
BEGIN
    IF EXISTS (SELECT FROM access.policy WHERE range IS NOT NULL)
        OR EXISTS (SELECT FROM access.log WHERE range IS NOT NULL) THEN
        RAISE EXCEPTION 'Range grants or range history prevent this downgrade' USING ERRCODE = 'check_violation';
    END IF;
END
$$;
-- +goose StatementEnd

DROP TRIGGER normalize_range ON access.policy;
ALTER TABLE access.policy DROP CONSTRAINT policy_value_kind;
ALTER TABLE access.policy DROP CONSTRAINT policy_range_valid;
DROP INDEX access.policy_range_key;

DROP FUNCTION data_proxy.checked_range(value jsonb);
DROP FUNCTION access.normalize_range();
