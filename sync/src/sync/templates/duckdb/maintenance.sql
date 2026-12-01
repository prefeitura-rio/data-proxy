{#
{
  "kind": "template",
  "description": "Run bounded DuckLake snapshot and data-file maintenance.",
  "inputs": {
    "max_compacted_files": "Maximum compaction outputs per table.",
    "rewrite_delete_threshold": "Minimum deleted fraction for file rewriting."
  }
}
#}
-- noqa: disable=LT05
CALL ducklake_merge_adjacent_files('dl', max_compacted_files => {{ max_compacted_files }});
CALL ducklake_rewrite_data_files('dl', delete_threshold => {{ rewrite_delete_threshold }});
