# pg_data_proxy rollout and rollback

This runbook covers the foreign-table cutover, not a DuckDB engine or DuckLake catalog upgrade.
The cutover does not change the DuckLake catalog format or rewrite Parquet files.
Keep the existing engine, catalog, signed-extension and native asynchronous I/O settings.

**Do not promote this release until the remaining S14 checks and an application-backed CNPG rehearsal pass.**
The local rehearsal below proves native PostgreSQL replication and SQL restoration. It does not prove CNPG, Parquet or old-image compatibility.

## Identify the active path

Run catalog checks with the configured administrative role on the primary and every reader:

```sql
SELECT pg_is_in_recovery(), current_setting('server_version');
SELECT e.extversion, n.nspname, pg_get_userbyid(e.extowner) AS owner
FROM pg_extension e JOIN pg_namespace n ON e.extnamespace=n.oid
WHERE e.extname='pg_data_proxy';
SELECT n.nspname,c.relname,c.relkind,s.srvname,f.ftoptions
FROM pg_class c JOIN pg_namespace n ON c.relnamespace=n.oid
LEFT JOIN pg_foreign_table f ON c.oid=f.ftrelid
LEFT JOIN pg_foreign_server s ON f.ftserver=s.oid
WHERE n.nspname='sales__orders' AND c.relname='people';
EXPLAIN (FORMAT JSON) SELECT * FROM sales__orders.people;
```

`relkind = 'f'` identifies a foreign table. `relkind = 'v'` identifies a legacy view.
A foreign scan reports `pg_data_proxy execution: private SPI executor`.
Compatible aggregate paths report `pg_data_proxy aggregation: DuckDB; complete groups`. Unsupported shapes retain PostgreSQL execution.
Ordinary EXPLAIN does not execute source readers. EXPLAIN ANALYZE does execute them.

Compare actual serving reads under request roles and their approved claim context, not only under an administrator.
Record SQLSTATEs and plans without recording tokens or private claim values.

## Preserve a rollback checkpoint

1. Record the deployed chart revision and immutable PostgreSQL, sync, proxy and PostgREST image digests.
2. Record the application and catalog Goose versions and extension owner/version. Keep the previous image artifacts available.
3. Follow [Backups](backups.md) for recoverable application and catalog backups.
4. Save serving definitions, owners and ACLs before cutover, including private routing functions, schema wrappers and per-table functions.
5. Inventory computed relationships, dependent views, custom grants, event triggers and nonstandard objects in served schemas.
6. Record object-store keys, versions or ETags, sizes and available checksums for the affected DuckLake prefixes.

For example, an administrative schema-only archive can capture SQL definitions:

```bash
pg_dump --dbname="$APP_DB_URL" --schema-only --format=custom \
  --schema=data_proxy --schema=sales__orders --file=serving-before.dump
pg_restore --list serving-before.dump > serving-before.list
```

Protect these files as database backups. They can contain function bodies and infrastructure details.
This archive does not replace a data backup. Do not blindly restore all its entries over an existing database.
Prepare a reviewed restore list containing only the serving objects that need restoration, plus their owners and ACLs.
Exclude existing schemas, application tables and table data. Include column grants and function grants where applicable.
Retained functions need compatibility review or reviewed replacement SQL, not blind recreation over existing objects.

## Roll out in two phases

1. Drain incoming API traffic through the approved gateway procedure. Freeze configuration edits and drain active synchronization and maintenance work.
2. Set `sync.replicas: 0`. Confirm that old workers and recovery pods actually stop. New-worker startup gates do not stop old workers.
3. Stage only the PostgreSQL image using the previous approved chart and application image digests.
   Keep migration and provisioning Jobs on their previous code during this phase.
4. Wait until every primary and standby uses the new image and reaches readiness. Verify availability and loading on each instance:

   ```sql
   SELECT name,default_version FROM pg_available_extensions WHERE name='pg_data_proxy';
   LOAD '$libdir/pg_data_proxy';
   ```

5. Only then deploy the matching application release through the existing approval flow.
   `migrate-db` applies migrations 38, 39 and 40 with the configured migration owner.
6. Reconcile every configured serving table, not only tables with source changes. Verify owners and restore any approved nonstandard relation grants.
   Reconciliation explicitly grants SELECT to the configured request role. Do not assume it restores unrelated custom ACLs.
7. Wait for replication replay and PostgREST schema-cache reload. Invalidate old proxy cache entries before admitting traffic.
8. Open fresh serving sessions on every instance. Verify rows, types, policy denials, counts, snapshots and native response headers.
   Measure cold-reader latency, memory, spill and fallback-source cost before admitting traffic.
9. Restart readers first, then primary through CNPG's approved procedure. Repeat serving checks after each restart and after failover.
10. Compare application data, grants and the saved object-store inventory. Resume workers and traffic only after the required checks pass.

A single upgrade that starts new migration Jobs before all readers have the library does not satisfy this order.
Do not deploy new sync with the old proxy, or the old view path with the new proxy.

The existing `provision` Job creates schemas and profiles. It does not replace all serving relations by itself.
`run_sync` performs idle reconciliation only when planning finds no source changes. A normal run can otherwise publish data and run maintenance.
A rehearsal that requires an unchanged Parquet inventory needs a reviewed reconciliation-only operation using `sync.views.reconcile.reconcile_views`.
The repository does not yet provide an operator CLI for that operation. Validate the chosen job in staging before production approval.

## Roll back SQL before the image

Keep traffic, new workers, recovery and maintenance stopped. Restore the recorded checkpoint, not a guessed migration version.
An old sync version can fail with `42809` when it encounters a foreign table where it expects a view.

1. Review the selected schemas and the saved restoration list. Resolve dependencies explicitly. Do not use CASCADE.
2. Drop only `pg_data_proxy` foreign tables in those schemas using the transactional SQL below.
3. Restore saved views, per-table functions, wrappers, owners and grants. Restore only the reviewed entries:

   ```bash
   pg_restore --dbname="$APP_DB_URL" --exit-on-error \
     --use-list=serving-restore.list serving-before.dump
   ```

4. Verify the restored views and request-role reads before continuing. Confirm that unrelated relations and application rows remain intact.
5. Remove unused plugin servers with plain `DROP SERVER`. Keep the plugin-capable image if any dependency remains.
6. Use the approved migration runner to return the application database to its recorded version.
   For a checkpoint at version 37, the newer runner must apply Down for 40, 39 and 38, in that order.
   Migration 38's Down refuses dependent objects. Never edit Goose history or migration checksums to force a downgrade.
7. Wait until every standby replays the SQL restoration. Confirm view paths and the expected extension state on every instance.
8. Restore the matching previous sync, proxy and PostgREST images. Downgrade PostgreSQL only after its required plugin dependencies disappear.
9. Reload PostgREST, invalidate proxy cache entries and repeat cold-reader checks. Compare data, grants and object-store inventory before resuming traffic.

Do not downgrade to an image with an incompatible DuckDB engine or DuckLake catalog reader. Never use this procedure for a PostgreSQL major downgrade.
Do not delete catalog rows, application tables, snapshots, PVCs or Parquet objects to make rollback succeed.

### Selected-schema foreign-table removal

In an administrative psql session, set the exact schema list:

```sql
\set schemas '{sales__orders,sales__customers}'
```

Preview a review copy with `\gexec` replaced by `;` before executing the removal.
The script affects every `pg_data_proxy` foreign table in the selected schemas, so include those definitions in the rollback checkpoint.
It leaves ordinary tables, views, other foreign wrappers and nonselected schemas alone.
A dependency failure aborts the whole transaction. In an interactive session, issue `ROLLBACK` after an error before further work.

```sql
{{#include ../../plugin/tests/regress/rollout/drop-foreign-tables.sql}}
```

## Troubleshooting

| SQLSTATE | Meaning                                                               | Action                                                                                           |
| -------- | --------------------------------------------------------------------- | ------------------------------------------------------------------------------------------------ |
| `58P01`  | Extension files or library are unavailable.                           | Install the approved image on every instance before migration.                                   |
| `55000`  | The installed extension has an incompatible version, schema or owner. | Compare the checkpoint and configured migration owner. Resolve the mismatch before retrying.     |
| `2BP01`  | Dependencies block removal.                                           | Review and restore dependencies explicitly. Never add CASCADE.                                   |
| `42809`  | Legacy view DDL targets a foreign table.                              | Stop the old reconciler and complete the reviewed SQL rollback.                                  |
| `42501`  | Permissions or trusted-reader ownership do not match.                 | Inspect owners, grants and request scope. Do not grant direct DuckDB execution to request roles. |

The FDW does not need an additional `shared_preload_libraries` entry.
Do not disable extension signatures or change asynchronous I/O settings to work around installation failures.

## Local rehearsal and release evidence

```bash
devenv --profile plugin tasks run plugin:test:rollout
```

The full plugin gate also runs this rehearsal after HTTP tests.
It creates two disposable native PostgreSQL servers and a physical streaming replica with `pg_basebackup`.
It applies the real extension-install migration, checks FDW reads and restart order, then restores a curated archive of legacy views and grants.
It verifies dependency refusal, transactional rollback, unrelated-object preservation and idempotent removal.
No production address is an input to this command. Logs and the archive remain under `$DEVENV_STATE/plugin-rollout.*/`.

The fixture uses ordinary PostgreSQL application tables, not DuckLake or Parquet.
Its report explicitly marks CNPG, Parquet, old-image and promotion/failover verification false. It does not replace an actual old container image.
Production approval still requires CNPG, pg_duckdb, signed-extension, object-store, old-image and complete HTTP evidence from an approved staging rehearsal.
ARM and GitHub runner execution require separate evidence. No command here authorizes a deployment, commit or release.
