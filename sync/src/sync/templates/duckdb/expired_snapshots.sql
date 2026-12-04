{#
{
  "kind": "template",
  "description": "Select old or excess snapshots after compaction, retaining the current snapshot.",
  "inputs": {
    "interval": "SQL literal of the retention interval.",
    "max_snapshots": "SQL literal of the positive snapshot count cap."
  }
}
#}
SELECT snapshot_id FROM (
    SELECT
        snapshot_id,
        snapshot_time,
        row_number() OVER (ORDER BY snapshot_id DESC) AS position
    FROM dl.snapshots()
) AS snapshots
WHERE snapshot_id <> (SELECT current.id FROM dl.current_snapshot() AS current)
    AND (
        position > {{ max_snapshots }}
        OR snapshot_time < now() - INTERVAL {{ interval }}
    )
ORDER BY snapshot_id;
