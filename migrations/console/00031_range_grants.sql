-- +goose Up
-- noqa: disable=PRS,CP02,RF05,RF06,LT05
-- Adds typed range grants without changing exact unit grants or column mappings.
-- Access history records the ranges, and cache identities include every bound.
-- Comparisons use numeric and temporal types, never text ordering. Down refuses
-- to discard range grants or their history.

ALTER TABLE access.policy ALTER COLUMN unit_id DROP NOT NULL;
ALTER TABLE access.policy ADD COLUMN range jsonb;
ALTER TABLE access.log ALTER COLUMN unit_id DROP NOT NULL;
ALTER TABLE access.log ADD COLUMN range jsonb;

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.checked_range(value jsonb) RETURNS jsonb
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

CREATE OR REPLACE FUNCTION data_proxy.range_predicate(value jsonb, column_type text, column_name text) RETURNS text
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
-- +goose StatementEnd

-- +goose StatementBegin
CREATE FUNCTION access.normalize_range() RETURNS trigger
LANGUAGE plpgsql SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF NEW.range IS NOT NULL THEN NEW.range := data_proxy.checked_range(NEW.range); END IF;
    RETURN NEW;
END
$$;
-- +goose StatementEnd

CREATE TRIGGER normalize_range BEFORE INSERT OR UPDATE ON access.policy
FOR EACH ROW EXECUTE FUNCTION access.normalize_range();
ALTER TABLE access.policy ADD CONSTRAINT policy_value_kind
CHECK ((unit_id IS NOT NULL) <> (range IS NOT NULL));
ALTER TABLE access.policy ADD CONSTRAINT policy_range_valid
CHECK (range IS NULL OR (unit_type <> '*' AND range = data_proxy.checked_range(range)));
CREATE UNIQUE INDEX policy_range_key ON access.policy (subject, scope, unit_type, range)
WHERE range IS NOT NULL;

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION access.log_change() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER SET search_path = pg_catalog, pg_temp AS $$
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
CREATE OR REPLACE FUNCTION data_proxy.scopes() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    IF EXISTS (SELECT FROM config.schemas s WHERE s.claim IS DISTINCT FROM 'preferred_username') THEN
        RETURN '{}'::jsonb;
    END IF;
    RETURN (
        SELECT coalesce(jsonb_object_agg(subject, digest), '{}'::jsonb)
        FROM (
            SELECT subject, encode(sha256(convert_to(jsonb_agg(
                jsonb_build_array(scope::text, unit_type,
                    CASE WHEN range IS NULL THEN jsonb_build_object('unit', unit_id)
                    ELSE jsonb_build_object('range', range) END)
                ORDER BY scope::text COLLATE "C", unit_type COLLATE "C", unit_id COLLATE "C", range::text COLLATE "C"
            )::text, 'UTF8')), 'hex') AS digest
            FROM access.policy GROUP BY subject
        ) AS digests
    );
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.rls_where(
  p_schema text,
  p_scope text,
  p_subject text,
  p_mappings jsonb,
  p_list_form boolean
) RETURNS text
LANGUAGE plpgsql STABLE AS $$
DECLARE
  v_where text;
BEGIN
  IF rbac.whole(p_schema) OR EXISTS (
    SELECT 1 FROM access.policy p
    WHERE p.subject = p_subject AND data_proxy.covers(p.scope, p_scope)
      AND p.unit_type = '*' AND p.unit_id = '*'
  ) THEN
    RETURN '';
  END IF;

  SELECT string_agg(term, ' OR ') INTO v_where
  FROM (
    SELECT
      CASE WHEN count(*) = 1 THEN min(rule_filter)
        ELSE '(' || string_agg(rule_filter, ' AND ' ORDER BY col, ut) || ')'
      END AS term
    FROM (
      SELECT
        col, ut, key,
        CASE WHEN unit_filter IS NULL THEN range_filter
            WHEN range_filter IS NULL THEN unit_filter
            ELSE '(' || unit_filter || ' OR ' || range_filter || ')' END AS rule_filter
      FROM (SELECT
        t.col,
        t.ut,
        coalesce(t.grp, -row_number() OVER (ORDER BY t.col, t.ut)) AS key,
        CASE
          WHEN count(p.unit_id) = 0 THEN NULL
          WHEN t.ty = 'VARCHAR[]' THEN
            format('list_has_any(%I, [%s])', t.col, string_agg(quote_literal(p.unit_id), ','))
          ELSE format(
            CASE WHEN p_list_form
              THEN 'CAST(%I AS VARCHAR) IN (SELECT unnest([%s]))'
              ELSE '%I IN (%s)'
            END,
            t.col,
            string_agg(quote_literal(p.unit_id), ',')
          )
        END AS unit_filter,
        '(' || string_agg(DISTINCT data_proxy.range_predicate(p.range, t.ty, t.col), ' OR ') || ')' AS range_filter
      FROM jsonb_to_recordset(p_mappings) AS t(col text, ut text, ty text, grp integer)
      LEFT JOIN access.policy p
        ON p.unit_type = t.ut AND p.subject = p_subject
        AND data_proxy.covers(p.scope, p_scope)
      GROUP BY t.grp, t.col, t.ty, t.ut) AS comparisons
    ) AS rules
    GROUP BY key
    HAVING bool_and(rule_filter IS NOT NULL)
  ) AS terms;

  IF v_where IS NULL THEN
    RETURN NULL;
  END IF;
  RETURN 'WHERE (' || v_where || ')';
END;
$$;
-- +goose StatementEnd


-- +goose StatementBegin
DO $cursor$
DECLARE
    definition text;
BEGIN
    IF to_regprocedure('data_proxy.changes(text,text,bigint,bigint)') IS NOT NULL THEN
        definition := pg_get_functiondef('data_proxy.changes(text,text,bigint,bigint)'::regprocedure);
        IF position('  v_view := ''dl_changes_'' || p_schema || ''_'' || p_table;' in definition) > 0 THEN
            EXECUTE replace(definition, '  v_view := ''dl_changes_'' || p_schema || ''_'' || p_table;', '  IF p_start IS NULL OR p_start < 0 OR v_end < p_start THEN
    RAISE EXCEPTION ''Invalid snapshot range'' USING ERRCODE = ''invalid_parameter_value'';
  END IF;
  PERFORM data_proxy.assert_snapshot_exists(p_start, p_schema);
  PERFORM data_proxy.assert_snapshot_exists(v_end, p_schema);

  v_view := ''dl_changes_'' || p_schema || ''_'' || p_table;');
        END IF;
    END IF;
END
$cursor$;
-- +goose StatementEnd
REVOKE ALL ON FUNCTION data_proxy.checked_range(jsonb), data_proxy.range_predicate(jsonb, text, text), access.normalize_range() FROM PUBLIC;
-- +goose ENVSUB ON
GRANT EXECUTE ON FUNCTION data_proxy.checked_range(jsonb) TO "${AUTH_USER_ROLE}";
-- +goose ENVSUB OFF
UPDATE rbac.revision SET value = value + 1;

-- +goose Down
-- noqa: disable=PRS,CP02,RF05,RF06,LT05

-- +goose StatementBegin
DO $$ BEGIN
    IF EXISTS (SELECT FROM access.policy WHERE range IS NOT NULL)
        OR EXISTS (SELECT FROM access.log WHERE range IS NOT NULL) THEN
        RAISE EXCEPTION 'Cannot remove range support while grants or audit history contain ranges';
    END IF;
END $$;
-- +goose StatementEnd
-- +goose StatementBegin
DO $cursor$
DECLARE
    definition text;
BEGIN
    IF to_regprocedure('data_proxy.changes(text,text,bigint,bigint)') IS NOT NULL THEN
        definition := pg_get_functiondef('data_proxy.changes(text,text,bigint,bigint)'::regprocedure);
        IF position('  IF p_start IS NULL OR p_start < 0 OR v_end < p_start THEN
    RAISE EXCEPTION ''Invalid snapshot range'' USING ERRCODE = ''invalid_parameter_value'';
  END IF;
  PERFORM data_proxy.assert_snapshot_exists(p_start, p_schema);
  PERFORM data_proxy.assert_snapshot_exists(v_end, p_schema);

  v_view := ''dl_changes_'' || p_schema || ''_'' || p_table;' in definition) > 0 THEN
            EXECUTE replace(definition, '  IF p_start IS NULL OR p_start < 0 OR v_end < p_start THEN
    RAISE EXCEPTION ''Invalid snapshot range'' USING ERRCODE = ''invalid_parameter_value'';
  END IF;
  PERFORM data_proxy.assert_snapshot_exists(p_start, p_schema);
  PERFORM data_proxy.assert_snapshot_exists(v_end, p_schema);

  v_view := ''dl_changes_'' || p_schema || ''_'' || p_table;', '  v_view := ''dl_changes_'' || p_schema || ''_'' || p_table;');
        END IF;
    END IF;
END
$cursor$;
-- +goose StatementEnd


-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.rls_where(
  p_schema text,
  p_scope text,
  p_subject text,
  p_mappings jsonb,
  p_list_form boolean
) RETURNS text
LANGUAGE plpgsql STABLE AS $$
DECLARE
  v_where text;
BEGIN
  IF rbac.whole(p_schema) OR EXISTS (
    SELECT 1 FROM access.policy p
    WHERE p.subject = p_subject AND data_proxy.covers(p.scope, p_scope)
      AND p.unit_type = '*' AND p.unit_id = '*'
  ) THEN
    RETURN '';
  END IF;

  SELECT string_agg(term, ' OR ') INTO v_where
  FROM (
    SELECT
      CASE WHEN count(*) = 1 THEN min(rule_filter)
        ELSE '(' || string_agg(rule_filter, ' AND ' ORDER BY col, ut) || ')'
      END AS term
    FROM (
      SELECT
        t.col,
        t.ut,
        coalesce(t.grp, -row_number() OVER (ORDER BY t.col, t.ut)) AS key,
        CASE
          WHEN count(p.unit_id) = 0 THEN NULL
          WHEN t.ty = 'VARCHAR[]' THEN
            format('list_has_any(%I, [%s])', t.col, string_agg(quote_literal(p.unit_id), ','))
          ELSE format(
            CASE WHEN p_list_form
              THEN 'CAST(%I AS VARCHAR) IN (SELECT unnest([%s]))'
              ELSE '%I IN (%s)'
            END,
            t.col,
            string_agg(quote_literal(p.unit_id), ',')
          )
        END AS rule_filter
      FROM jsonb_to_recordset(p_mappings) AS t(col text, ut text, ty text, grp integer)
      LEFT JOIN access.policy p
        ON p.unit_type = t.ut AND p.subject = p_subject
        AND data_proxy.covers(p.scope, p_scope)
      GROUP BY t.grp, t.col, t.ty, t.ut
    ) AS rules
    GROUP BY key
    HAVING bool_and(rule_filter IS NOT NULL)
  ) AS terms;

  IF v_where IS NULL THEN
    RETURN NULL;
  END IF;
  RETURN 'WHERE (' || v_where || ')';
END;
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION data_proxy.scopes() RETURNS jsonb
LANGUAGE plpgsql STABLE SECURITY DEFINER
SET search_path = pg_catalog, pg_temp AS $$
BEGIN
    -- The proxy names a subject by the claim preferred_username. A schema with another claim reads its rows by
    -- another name, so the proxy must not share its entries between subjects.
    IF EXISTS (
        SELECT 1 FROM config.schemas AS s
        WHERE s.claim IS DISTINCT FROM 'preferred_username'
    ) THEN
        RETURN '{}'::jsonb;
    END IF;

    RETURN (
        SELECT coalesce(jsonb_object_agg(subject, digest), '{}'::jsonb)
        FROM (
            SELECT
                subject,
                md5(string_agg(
                    scope::text || '|' || unit_type || '|' || unit_id,
                    E'\n' ORDER BY scope::text COLLATE "C", unit_type COLLATE "C", unit_id COLLATE "C"
                )) AS digest
            FROM access.policy
            GROUP BY subject
        ) AS digests
    );
END
$$;
-- +goose StatementEnd

-- +goose StatementBegin
CREATE OR REPLACE FUNCTION access.log_change() RETURNS trigger
LANGUAGE plpgsql SECURITY DEFINER
SET search_path = pg_catalog, pg_temp AS $$
DECLARE
    v_changed access.policy := CASE WHEN TG_OP = 'INSERT' THEN new ELSE old END;
BEGIN
    INSERT INTO access.log (subject, scope, unit_type, unit_id, action)
    VALUES (v_changed.subject, v_changed.scope, v_changed.unit_type, v_changed.unit_id, lower(TG_OP));
    RETURN NULL;
END
$$;
-- +goose StatementEnd

DROP TRIGGER normalize_range ON access.policy;
DROP FUNCTION access.normalize_range();
DROP INDEX access.policy_range_key;
ALTER TABLE access.policy DROP CONSTRAINT policy_range_valid;
ALTER TABLE access.policy DROP CONSTRAINT policy_value_kind;
ALTER TABLE access.policy DROP COLUMN range;
ALTER TABLE access.policy ALTER COLUMN unit_id SET NOT NULL;
ALTER TABLE access.log DROP COLUMN range;
ALTER TABLE access.log ALTER COLUMN unit_id SET NOT NULL;
DROP FUNCTION data_proxy.range_predicate(jsonb, text, text);
DROP FUNCTION data_proxy.checked_range(jsonb);
UPDATE rbac.revision SET value = value + 1;
