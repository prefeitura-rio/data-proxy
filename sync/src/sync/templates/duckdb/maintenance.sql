{# Run bounded DuckLake snapshot and data-file maintenance. #}
-- noqa: disable=LT05
CALL ducklake_merge_adjacent_files('dl', max_compacted_files => {{ max_compacted_files }});
CALL ducklake_rewrite_data_files('dl', delete_threshold => {{ rewrite_delete_threshold }});
