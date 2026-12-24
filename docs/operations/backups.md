# Backups

A sync rebuilds application tables from the source. It doesn't rebuild access grants, the configuration or the storage keys of the schemas. The chart backs up the tables that nothing else rebuilds.

## Operation

```mermaid
{{#include ../diagrams/backup-flow.mmd}}
```

Set `jobs.backup.enabled` to create the backup CronJob. The tables store the data of every project, so one run backs up all of them.

Every run dumps and uploads all eight tables. The run fails if one dump or upload fails, and it prunes the access audit only after every upload succeeds.

| Table | Database | Object |
| --- | --- | --- |
| `access.policies` | `data-proxy` | `access.policies.dump` |
| `access.audit` | `data-proxy` | `access.audit.dump` |
| `config.projects` | `data-proxy` | `config.projects.dump` |
| `config.schemas` | `data-proxy` | `config.schemas.dump` |
| `config.tables` | `data-proxy` | `config.tables.dump` |
| `config.rls` | `data-proxy` | `config.rls.dump` |
| `config.audit` | `data-proxy` | `config.audit.dump` |
| `signer.keys` | `ducklake` | `signer.keys.dump` |

The Job then calls `access.prune_log` to prune rows older than `jobs.backup.accessLog.retentionDays`. The objects are in this folder:

```text
<jobs.backup.prefix>/<date>/
```

The chart default prefix is:

```text
backups
```

These dumps omit catalog metadata, workflow state and Parquet files. `signer.keys` holds sealed secrets, and the dump keeps them sealed. Enable the separate database backup to protect the whole PostgreSQL state.

## Configuration

```yaml
jobs:
  backup:
    enabled: true
    schedule: "0 3 * * *"
    prefix: backups
    accessLog:
      retentionDays: 90
    s3:
      endpointURL: https://storage.googleapis.com
      bucket: access-policy-backups
      existingSecret: data-proxy-backups
```

`jobs.backup.s3.existingSecret` must name a Secret with `S3_ACCESS_KEY` and `S3_SECRET_KEY` for the separate backup service. The database Secret supplies the password of the `ops` role. The backup CronJob and the cleanup CronJob both connect as that role, like every other internal workload.

The default schedule is daily at 03:00 UTC. Configure bucket lifecycle rules for retention. The chart doesn't delete backup objects.

## Verify a backup

Configure rclone with credentials for the separate backup service. Download the dump to a file and inspect it before restoring:

```bash
rclone copyto \
  ":s3:<bucket>/backups/<date>/access.policies.dump" \
  access.policies.dump

pg_restore --list access.policies.dump
```

## Restore

1. Download the reviewed dump from the separate backup service.
2. Restore it into a temporary database or table.
3. Compare it with the live table.
4. Apply reviewed rows only.

Restore the configuration tables in this order, because of their foreign keys: `projects`, `schemas`, `tables`, `rls`. `config.audit.dump` has no dependency.

The tables of a backup are listed in `chart/files/config/backup.nuon`. Backups before this layout use the objects `policy.dump` and `log.dump` for the access tables.

Don't load an unreviewed backup into a live table.

## Database backup

The whole database, with the DuckLake catalogs and the console data, has its own backup. Set `cnpg.backup.enabled` to turn it on. CloudNativePG (CNPG) then archives the write-ahead log (WAL) and takes a base backup each day, through the Barman Cloud plugin.

The plugin must run in the cluster before you turn the backup on, because the chart creates an `ObjectStore` that the plugin owns. The plugin has its own Helm chart, `plugin-barman-cloud`, in the namespace of the CNPG operator.

| Value | Contains |
| --- | --- |
| `cnpg.backup.bucket`, `cnpg.backup.destinationPath` | The bucket and the prefix of the backups. |
| `cnpg.backup.endpointURL` | The S3-compatible endpoint. For GCS, use `https://storage.googleapis.com`. |
| `cnpg.backup.existingSecret` | A Secret with `S3_ACCESS_KEY` and `S3_SECRET_KEY`. |
| `cnpg.backup.schedule` | The schedule of the base backups, with six fields. The first one is the seconds. |
| `cnpg.backup.retention` | The age after which the plugin deletes a backup and its WAL files. |

The chart takes the first base backup when it creates the schedule. `kubectl get backup` lists the backups, and `kubectl get cluster -o jsonpath='{.status.firstRecoverabilityPoint}'` shows the oldest point that you can restore.

The chart tells the AWS client to add checksums only when the storage requires them, because GCS refuses the default. A replica that falls behind catches up from the archive. The chart also limits what a replication slot keeps with `max_slot_wal_keep_size`, which is 8 GB by default. Without a limit, a slot that stops could fill the disk of the primary. Set a larger value in `cnpg.postgresql.parameters` for a larger disk.

## Turn the backup on in a running cluster

Enabling the plugin changes instance pods and can restart database processes. Take a verified backup and plan a maintenance window before changing a running cluster.

Check the upgrade and switchover procedures for your installed CNPG and Barman Cloud plugin versions. Use the matching version of the [CNPG documentation](https://cloudnative-pg.io/documentation/) rather than a generic controller-status patch.

Do not edit Cluster status to force recovery without a version-specific recovery procedure. Review image and PostgreSQL parameter changes separately before applying them together.

## Restore the database

Restore the database with the recovery of the whole cluster. Create a new cluster with `bootstrap.recovery` that names the object store as its source. Check the new cluster before you point any workload at it, and keep the old cluster until the check ends.

## Upgrade PostgreSQL to a new major version

Don't change `cnpg.image` to a new major version in place. The image of `pg_duckdb` links `libduckdb.so` by an absolute path, so the CloudNativePG upgrade job can't start the old server. The job fails in seconds, and Helm rolls the release back.

Create a new cluster that imports the old one instead, with `bootstrap.initdb.import` of the type `monolith`. See the [CloudNativePG import guide](https://cloudnative-pg.io/documentation/current/database_import/). Stop the writers first, because the import copies one snapshot. Run a base backup before you start, and check the row counts of both clusters before you delete the old one.
