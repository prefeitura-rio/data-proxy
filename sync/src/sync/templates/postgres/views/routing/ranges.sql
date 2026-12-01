{#
{
  "kind": "template",
  "description": "Validate structured range grants and render typed scalar comparisons.",
  "inputs": {"schema": "PostgreSQL schema of the routing helpers."}
}
#}
-- noqa: disable=CP02,LT05
CREATE OR REPLACE FUNCTION {{ schema }}.checked_range(value jsonb) RETURNS jsonb
LANGUAGE plpgsql IMMUTABLE STRICT SET search_path = pg_catalog, pg_temp SET timezone = 'UTC' AS $$
DECLARE
    kind text := value ->> 'type';
    bounds text := coalesce(value ->> 'bounds', '[]');
    low text := value ->> 'lower';
    high text := value ->> 'upper';
    empty boolean;
BEGIN
    IF jsonb_typeof(value) IS DISTINCT FROM 'object' OR kind IS NULL
        OR kind NOT IN ('number', 'date', 'timestamp', 'timestamptz')
        OR bounds NOT IN ('[]', '[)', '(]', '()') OR (low IS NULL AND high IS NULL)
        OR EXISTS (SELECT FROM jsonb_each(value) item
            WHERE item.key NOT IN ('type', 'lower', 'upper', 'bounds')
                OR jsonb_typeof(item.value) NOT IN ('string', 'null'))
        OR (value ? 'bounds' AND jsonb_typeof(value -> 'bounds') <> 'string') THEN
        RAISE EXCEPTION 'A range needs a supported type, string bounds and at least one endpoint' USING ERRCODE = 'check_violation';
    END IF;
    IF kind = 'number' THEN
        IF length(coalesce(low, '')) > 128 OR length(coalesce(high, '')) > 128
            OR (low IS NOT NULL AND low !~ '^[+-]?(\d+(\.\d*)?|\.\d+)([eE][+-]?\d{1,2})?$')
            OR (high IS NOT NULL AND high !~ '^[+-]?(\d+(\.\d*)?|\.\d+)([eE][+-]?\d{1,2})?$')
            OR low::numeric IN ('NaN'::numeric, 'Infinity'::numeric, '-Infinity'::numeric)
            OR high::numeric IN ('NaN'::numeric, 'Infinity'::numeric, '-Infinity'::numeric)
            OR length(ltrim(split_part(abs(coalesce(low, high)::numeric)::text, '.', 1), '0')) + scale(trim_scale(coalesce(low, high)::numeric)) > 38
            OR length(ltrim(split_part(abs(coalesce(high, low)::numeric)::text, '.', 1), '0')) + scale(trim_scale(coalesce(high, low)::numeric)) > 38 THEN
            RAISE EXCEPTION 'Numeric range endpoints must be finite and fit 38 decimal digits' USING ERRCODE = 'check_violation';
        END IF;
        empty := isempty(numrange(low::numeric, high::numeric, bounds));
    ELSIF kind = 'date' THEN
        IF (low IS NOT NULL AND low !~ '^\d{4}-\d{2}-\d{2}$')
            OR (high IS NOT NULL AND high !~ '^\d{4}-\d{2}-\d{2}$') THEN
            RAISE EXCEPTION 'Date endpoints must use YYYY-MM-DD' USING ERRCODE = 'check_violation';
        END IF;
        empty := isempty(daterange(low::date, high::date, bounds));
    ELSE
        IF (low IS NOT NULL AND low !~ '^\d{4}-\d{2}-\d{2}[T ]([01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](\.\d{1,6})?(Z|[+-]\d{2}:\d{2})?$')
            OR (high IS NOT NULL AND high !~ '^\d{4}-\d{2}-\d{2}[T ]([01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9](\.\d{1,6})?(Z|[+-]\d{2}:\d{2})?$')
            OR (kind = 'timestamptz' AND ((low IS NOT NULL AND low !~ '(Z|[+-]\d{2}:\d{2})$') OR (high IS NOT NULL AND high !~ '(Z|[+-]\d{2}:\d{2})$')))
            OR (kind = 'timestamp' AND (low ~ '(Z|[+-]\d{2}:\d{2})$' OR high ~ '(Z|[+-]\d{2}:\d{2})$')) THEN
            RAISE EXCEPTION 'Use ISO timestamps with at most six fractional digits and offsets only for timestamptz' USING ERRCODE = 'check_violation';
        END IF;
        IF kind = 'timestamp' THEN empty := isempty(tsrange(low::timestamp, high::timestamp, bounds));
        ELSE empty := isempty(tstzrange(low::timestamptz, high::timestamptz, bounds));
        END IF;
    END IF;
    IF empty THEN
        RAISE EXCEPTION 'A range cannot be empty' USING ERRCODE = 'check_violation';
    END IF;
    RETURN jsonb_strip_nulls(value) || jsonb_build_object('bounds', bounds);
EXCEPTION WHEN data_exception THEN
    RAISE EXCEPTION 'Invalid or reversed range endpoints' USING ERRCODE = 'check_violation';
END
$$;

CREATE OR REPLACE FUNCTION {{ schema }}.range_predicate(value jsonb, column_type text, column_name text) RETURNS text
LANGUAGE plpgsql IMMUTABLE STRICT SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    kind text := value ->> 'type';
    low text := value ->> 'lower';
    high text := value ->> 'upper';
    bounds text := value ->> 'bounds';
    condition text;
    low_sql text;
    high_sql text;
    literal_type text;
    digits integer;
    fraction integer := 0;
    specification text[];
    required_fraction integer;
BEGIN
    IF value IS NULL THEN RETURN NULL; END IF;
    IF kind = 'number' THEN
        IF column_type IN ('TINYINT', 'SMALLINT', 'INTEGER', 'INT', 'BIGINT', 'UTINYINT', 'USMALLINT', 'UINTEGER', 'UBIGINT') THEN
            digits := CASE column_type WHEN 'BIGINT' THEN 19 WHEN 'UBIGINT' THEN 20 ELSE 10 END;
        ELSIF column_type ~ '^(DECIMAL|NUMERIC)\(\d+,\d+\)$' THEN
            specification := regexp_match(column_type, '\((\d+),(\d+)\)');
            digits := specification[1]::integer - specification[2]::integer;
            fraction := specification[2]::integer;
        ELSIF column_type NOT IN ('FLOAT', 'REAL', 'DOUBLE') THEN RETURN NULL;
        END IF;
        required_fraction := greatest(coalesce(scale(trim_scale(low::numeric)), 0), coalesce(scale(trim_scale(high::numeric)), 0), fraction);
        IF digits IS NOT NULL AND (
            digits + required_fraction > 38
            OR length(ltrim(split_part(abs(coalesce(low, high)::numeric)::text, '.', 1), '0')) + required_fraction > 38
            OR length(ltrim(split_part(abs(coalesce(high, low)::numeric)::text, '.', 1), '0')) + required_fraction > 38
        ) THEN
            RAISE EXCEPTION 'Range precision exceeds a lossless numeric comparison' USING ERRCODE = 'invalid_parameter_value';
        END IF;
        low_sql := trim_scale(low::numeric)::text;
        high_sql := trim_scale(high::numeric)::text;
        IF required_fraction > 0 AND digits IS NOT NULL THEN
            -- Explicit common precision prevents DuckDB rounding a bound to the column scale.
            literal_type := format('DECIMAL(38,%s)', required_fraction);
            column_name := format('CAST(%I AS %s)', column_name, literal_type);
            low_sql := format('CAST(%L AS %s)', low_sql, literal_type);
            high_sql := format('CAST(%L AS %s)', high_sql, literal_type);
        ELSE column_name := format('%I', column_name);
        END IF;
    ELSE
        IF kind = 'date' AND column_type = 'DATE' THEN literal_type := 'DATE';
        ELSIF kind = 'timestamp' AND column_type IN ('TIMESTAMP', 'TIMESTAMP_S', 'TIMESTAMP_MS', 'TIMESTAMP_NS') THEN literal_type := 'TIMESTAMP';
        ELSIF kind = 'timestamptz' AND column_type IN ('TIMESTAMPTZ', 'TIMESTAMP WITH TIME ZONE') THEN literal_type := 'TIMESTAMPTZ';
        ELSE RETURN NULL;
        END IF;
        low_sql := format('%s %L', literal_type, low);
        high_sql := format('%s %L', literal_type, high);
        column_name := format('%I', column_name);
    END IF;
    condition := format('isfinite(%s)', column_name);
    IF low IS NOT NULL THEN condition := condition || format(' AND %s %s %s', column_name, CASE WHEN left(bounds, 1) = '[' THEN '>=' ELSE '>' END, low_sql); END IF;
    IF high IS NOT NULL THEN condition := condition || format(' AND %s %s %s', column_name, CASE WHEN right(bounds, 1) = ']' THEN '<=' ELSE '<' END, high_sql); END IF;
    RETURN '(' || condition || ')';
END
$$;

REVOKE ALL ON FUNCTION {{ schema }}.checked_range(jsonb), {{ schema }}.range_predicate(jsonb, text, text) FROM PUBLIC;
