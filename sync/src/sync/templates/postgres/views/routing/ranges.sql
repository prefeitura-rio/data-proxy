{#
{
  "kind": "template",
  "description": "Render typed scalar comparisons for validated range grants.",
  "inputs": {"schema": "PostgreSQL schema of the routing helpers."}
}
#}
-- noqa: disable=CP02,LT05
CREATE OR REPLACE FUNCTION {{ schema }}.range_predicate(value jsonb, column_type text, column_name text) RETURNS text
LANGUAGE plpgsql IMMUTABLE STRICT SET search_path = pg_catalog, pg_temp SET timezone = 'UTC' AS $$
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
    lower_number numeric;
    upper_number numeric;
    lower_digits integer;
    upper_digits integer;
    column_sql text := format('%I', column_name);
BEGIN
    IF kind = 'number' THEN
        IF column_type IN ('TINYINT', 'SMALLINT', 'INTEGER', 'INT', 'BIGINT', 'UTINYINT', 'USMALLINT', 'UINTEGER', 'UBIGINT') THEN
            digits := CASE column_type WHEN 'BIGINT' THEN 19 WHEN 'UBIGINT' THEN 20 ELSE 10 END;
        ELSIF column_type ~ '^(DECIMAL|NUMERIC)\(\d+,\d+\)$' THEN
            specification := regexp_match(column_type, '\((\d+),(\d+)\)');
            digits := specification[1]::integer - specification[2]::integer;
            fraction := specification[2]::integer;
        ELSIF column_type NOT IN ('FLOAT', 'REAL', 'DOUBLE') THEN RETURN NULL;
        END IF;
        lower_number := low::numeric;
        upper_number := high::numeric;
        required_fraction := greatest(coalesce(scale(trim_scale(lower_number)), 0), coalesce(scale(trim_scale(upper_number)), 0), fraction);
        lower_digits := length(ltrim(split_part(abs(coalesce(lower_number, upper_number))::text, '.', 1), '0'));
        upper_digits := length(ltrim(split_part(abs(coalesce(upper_number, lower_number))::text, '.', 1), '0'));
        IF digits IS NOT NULL AND (
            digits + required_fraction > 38
            OR lower_digits + required_fraction > 38
            OR upper_digits + required_fraction > 38
        ) THEN
            RAISE EXCEPTION 'Range precision exceeds a lossless numeric comparison' USING ERRCODE = 'invalid_parameter_value';
        END IF;
        low_sql := trim_scale(lower_number)::text;
        high_sql := trim_scale(upper_number)::text;
        IF required_fraction > 0 AND digits IS NOT NULL THEN
            -- Explicit common precision prevents DuckDB rounding a bound to the column scale.
            literal_type := format('DECIMAL(38,%s)', required_fraction);
            column_sql := format('CAST(%I AS %s)', column_name, literal_type);
            low_sql := format('CAST(%L AS %s)', low_sql, literal_type);
            high_sql := format('CAST(%L AS %s)', high_sql, literal_type);
        END IF;
    ELSE
        IF kind = 'date' AND column_type = 'DATE' THEN literal_type := 'DATE';
        ELSIF kind = 'timestamp' AND column_type IN ('TIMESTAMP', 'TIMESTAMP_S', 'TIMESTAMP_MS', 'TIMESTAMP_NS') THEN literal_type := 'TIMESTAMP';
        ELSIF kind = 'timestamptz' AND column_type IN ('TIMESTAMPTZ', 'TIMESTAMP WITH TIME ZONE') THEN literal_type := 'TIMESTAMPTZ';
        ELSE RETURN NULL;
        END IF;
        CASE kind
            WHEN 'date' THEN
                low := to_char(low::date, 'YYYY-MM-DD');
                high := to_char(high::date, 'YYYY-MM-DD');
            WHEN 'timestamp' THEN
                low := to_char(low::timestamp, 'YYYY-MM-DD"T"HH24:MI:SS.US');
                high := to_char(high::timestamp, 'YYYY-MM-DD"T"HH24:MI:SS.US');
            ELSE
                low := to_char(low::timestamptz, 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"');
                high := to_char(high::timestamptz, 'YYYY-MM-DD"T"HH24:MI:SS.US"Z"');
        END CASE;
        low_sql := format('%s %L', literal_type, low);
        high_sql := format('%s %L', literal_type, high);
    END IF;
    condition := format('isfinite(%s)', column_sql);
    IF low IS NOT NULL THEN condition := condition || format(' AND %s %s %s', column_sql, CASE WHEN left(bounds, 1) = '[' THEN '>=' ELSE '>' END, low_sql); END IF;
    IF high IS NOT NULL THEN condition := condition || format(' AND %s %s %s', column_sql, CASE WHEN right(bounds, 1) = ']' THEN '<=' ELSE '<' END, high_sql); END IF;
    RETURN '(' || condition || ')';
END
$$;

REVOKE ALL ON FUNCTION {{ schema }}.range_predicate(jsonb, text, text) FROM PUBLIC;
