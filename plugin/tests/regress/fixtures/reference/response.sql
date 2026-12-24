{# The WHERE clause helper of the scan readers. #}

CREATE OR REPLACE FUNCTION {{ schema }}.and_where(
  p_where text, p_condition text
) RETURNS text
LANGUAGE sql IMMUTABLE AS $$
  SELECT CASE
    WHEN p_condition IS NULL OR p_condition = 'TRUE' THEN p_where
    WHEN p_where = '' THEN 'WHERE (' || p_condition || ')'
    ELSE p_where || ' AND (' || p_condition || ')'
  END
$$;
