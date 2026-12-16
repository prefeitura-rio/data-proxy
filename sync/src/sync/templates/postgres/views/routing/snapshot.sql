{# Validate retained change-feed cursors. #}

CREATE OR REPLACE FUNCTION {{ schema }}.assert_snapshot_exists(
  p_snapshot bigint, p_metadata_schema text
) RETURNS void
LANGUAGE plpgsql STABLE AS $$
DECLARE
  v_found bigint;
BEGIN
  PERFORM duckdb.raw_query(
    'CREATE OR REPLACE VIEW dl_snapshot_check AS '
    || format('SELECT count(*) AS n FROM %I.snapshots() WHERE snapshot_id = ', 'dl_' || p_metadata_schema) || p_snapshot
  );

  SELECT r['n']::bigint INTO v_found FROM duckdb.query('SELECT n FROM dl_snapshot_check') r;

  IF v_found = 0 THEN
    RAISE EXCEPTION 'snapshot % does not exist', p_snapshot USING ERRCODE = 'PT404';
  END IF;
END;
$$;
