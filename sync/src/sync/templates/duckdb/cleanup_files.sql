{#
{
  "kind": "template",
  "description": "Clean unreferenced files after the existing age-based grace period.",
  "inputs": {"interval": "SQL literal of the file cleanup grace interval."}
}
#}
CALL ducklake_cleanup_old_files('dl', older_than => now() - INTERVAL {{ interval }});
CALL ducklake_delete_orphaned_files(
    'dl', older_than => now() - INTERVAL {{ interval }}
);
