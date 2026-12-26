{# Clean unreferenced files after the grace period of existing files. #}
CALL ducklake_cleanup_old_files(
    'dl', older_than => now() - INTERVAL {{ grace_interval }}
);
CALL ducklake_delete_orphaned_files(
    'dl', older_than => now() - INTERVAL {{ grace_interval }}
);
