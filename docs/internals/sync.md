# Sync internals

**Read this when** you change a workflow, a source adapter or the publication step.

| Job | Code |
| --- | --- |
| Workflows | `sync/src/sync/dbos/workflows.py` |
| Steps | `sync/src/sync/dbos/steps.py` |
| Source adapters | `sync/src/sync/sources/` |
| SQL templates | `sync/src/sync/templates/` |
| Planning | `sync/src/sync/planning.py` |


The [Sync guide](../sync.md) describes the process for users. This page describes worker orchestration, storage operations and extension points.

## Configuration snapshot

The sync configuration is data in the `config.projects`, `config.schemas`, `config.tables` and `config.rls` tables. The console and Terraform manage these rows through the API. See [Configuration tables](console.md#configuration-tables).

`config.current()` renders the database configuration as a project-grouped JSON document. Each sync run reads this document from PostgreSQL once at its start and keeps it throughout the run. Later configuration changes apply to subsequent runs.

Configuration lives in database rows. Administrators create schemas and tables through the API, Terraform or console. See [Initialization](../k8s.md).

This example shows the JSON representation that `config.current()` returns:

```json
{
  "projects": {
    "sales": {
      "schemas": {
        "orders": {
          "connection": "test",
          "claim": "preferred_username",
          "tables": [
            {
              "name": "project.dataset.events",
              "strategy": "partitioned",
              "n": 7,
              "ducklake": { "sort": ["event_time", "unit_id"] },
              "rls": [{ "conditions": [{ "column": "unit_id", "attribute": "unit" }] }]
            }
          ]
        }
      }
    }
  }
}
```

## Schema fields

The JSON fields correspond to these database columns and related rows:

| Field                | Stored in                  | Required                | Meaning                                                                    |
| -------------------- | -------------------------- | ----------------------- | -------------------------------------------------------------------------- |
| `connection`        | `config.schemas.connection` | Yes                    | Named deployment connection. No default. Its registry entry selects the adapter type. |
| `claim`              | `config.schemas.claim`     | When a table uses `rls` | JWT claim matched against `access.policies.subject`.                       |
| `tables`             | `config.tables`            | No                      | Tables that belong to the schema.                                          |
| `ducklake.encrypted` | `config.schemas.encrypted` | No                      | Catalog encryption. Defaults to false.                                     |

The deployment supplies `config.connections(name, type)` as a read-only registry for request roles.
Connection settings and credential references stay in the plugin configuration of `PLUGINS_CONFIG_DIR`, not in schema rows or exports.
Credential content stays in Secret mounts or the workload identity provider.
The example uses connection `test` with the BigQuery adapter. Several named connections can use that adapter with separate identities.

The schema key is its short name inside a project. The engine resolves `sales.orders` to the physical schema `sales__orders`. The column `config.tables.schema` determines which tables belong to each schema.

The console export, Terraform and the engine read this same project-grouped document through `config.current()`. Empty projects remain in exports. Imports require a top-level `projects` object. Each project contains a `schemas` object keyed by short schema name.

## Table fields

Each table has a row in `config.tables`. The JSON representation groups it under its schema and includes related row rules.

| Field                   | Stored in                    | Required | Meaning                                                                                           |
| ----------------------- | ---------------------------- | -------- | ------------------------------------------------------------------------------------------------- |
| `name`                  | `config.tables.name`         | Yes      | Source table reference. BigQuery uses `project.dataset.table`.                                    |
| `strategy`              | `config.tables.strategy`     | Yes      | `full` replaces the DuckLake table. `partitioned` updates physical partitions.                    |
| `n`                     | `config.tables.n`            | No       | Keep the newest `n` time partitions.                                                              |
| `backends`              | `config.tables.backends`     | No       | Ordered read backends. Default: `[{"backend":"duckdb","source":"ducklake","coverage":"synced"}]`. |
| `cache_ttl`             | `config.tables.cache_ttl`    | No       | Proxy cache lifetime in seconds.                                                                  |
| `unique_key`            | `config.tables.unique_key`   | No       | A column that is unique and never NULL. Top-N limit pushdown needs it.                            |
| `rls`                   | `config.rls`                 | No       | Row rules, each with one condition or more. See [Security](../security.md).                    |
| `ducklake.sort`         | `config.tables.sort`         | No       | Sort columns of the table.                                                                        |
| `ducklake.partitioning` | `config.tables.partitioning` | No       | Partition columns and transforms.                                                                 |

Ingestion uses the schema connection independently of read backends. A table with no row rules returns no row, except to a wildcard claim or a `*` grant.

## Execution model

> **Watch out**
> - A run reads the configuration once at its start. A later change applies to the next run.
> - Workflow code must stay deterministic, because DBOS replays it. Put external I/O in a step.
> - Each DuckDB task owns its connection and its spill folder. Never share them.

DBOS and PostgreSQL own workflow progress and orchestration state. Redis remains a cache. Workflow decisions stay deterministic during replay, and DBOS steps contain external I/O. Recovery uses DBOS checkpoints rather than a parallel progress tracker.

The source adapter owns access to its backend. Shared workflow code coordinates adapter contracts instead of issuing backend-specific queries. Each concurrent DuckDB task owns its connection and resource limits. See [DuckDB memory and spill](ducklake.md#duckdb-memory-and-spill) for the connection and row-group budgets.

## Worked example

Follow the table `project.dataset.events` of the schema `sales.orders` from the example above.

1. `config.current()` returns the table in the snapshot. A run reads that snapshot once.
2. A dump task reads the source with the `test` connection and writes DuckDB files.
3. `publish_schema` writes the files into DuckLake and calls `data_proxy.publish`. This creates the foreign table `sales__orders.events`.
4. The sync service counts up the data generation of `sales__orders`. The proxy then drops the old cached answers of that schema.
5. A client calls `GET /sales/orders/events`. PostgREST reads the foreign table, and the plugin asks the `duckdb` backend for rows.

## Workflows

Each row of the table names one workflow or step, its work and its result.

| Component                    | Work                                                                                                                                      | Result                                                                                      |
| ---------------------------- | ----------------------------------------------------------------------------------------------------------------------------------------- | ------------------------------------------------------------------------------------------- |
| `run_sync`                   | Plans changed tables and partitions.                                                                                                      | Enqueues dump and publish workflows.                                                        |
| `dump_task`                  | Extracts source data.                                                                                                                     | Writes independent scratch Parquet files.                                                   |
| `seed_schemas`               | Reconciles the PostgreSQL foreign tables of every table in a planned schema, and rebuilds the tables whose stored signature changed. | Returns whether the serving definitions changed.                                                       |
| `reconcile_idle_schemas`     | Reconciles the PostgreSQL foreign tables of the scope when the plan has no change.                                                   | Returns whether the serving definitions changed.                                                       |
| `publish_schema`             | Inserts scratch Parquet into the schema catalog.                                                                                          | The commit creates a snapshot that every instance sees after replication.                   |
| `apply_ducklake_maintenance` | Runs after publication and through scheduled maintenance.                                                                                 | Merges and rewrites files, expires snapshots, then removes eligible old and orphaned files. |
| `run_maintenance`            | Runs every 30 minutes through the internal `ducklake-maintenance` schedule.                                                               | Queues maintenance for each configured schema, including idle catalogs.                     |
| `maintain_schema`            | Shares the schema partition of the publish queue.                                                                                         | Checks current configuration and catalog existence before maintenance.                      |
| `finalize_run`               | Removes scratch objects and advances cache generations for the schemas of the run.                                                        | Keeps the DuckLake data prefix intact.                                                      |
| `provision_schemas`          | Runs provisioning and publishes the Swagger schema list.                                                                                  | Removes storage identities for deleted schemas.                                             |
| `cleanup_tables`             | Removes deleted tables, their files and their state.                                                                                      | Removes obsolete storage identities.                                                        |
| `reload_proxy`               | Waits for standby replay and contacts the proxy pods.                                                                                     | Requests a proxy configuration reload.                                                      |
| `cancel_run`                 | Cancels a run and its child workflows.                                                                                                    | Stops the run.                                                                              |
| `resume_run`                 | Returns a cancelled run to the sync queue.                                                                                                | Continues from its last completed step.                                                     |
| `reconcile_schedules`        | Publishes Swagger schemas and reconciles sync schedules.                                                                                  | Creates the maintenance schedule when absent.                                               |
| `pause_schedule`             | Pauses the named schedule.                                                                                                                | Prevents future scheduled starts.                                                           |
| `resume_schedule`            | Resumes the named schedule.                                                                                                               | Allows future scheduled starts.                                                             |
| `set_schedule`               | Replaces the cron expression of a schedule.                                                                                               | Preserves its context, queue, time zone, backfill setting and paused state.                 |

A run without a data change still reconciles the foreign tables of its scope. Each foreign table stores its serving signature, so the step republishes only a table whose definition changed. This is how a new release reaches a table that did not change. A run that dumps some tables does the same for every table of its planned schemas, so one run applies a release. The step reads the column types of each table from the source, so each run costs one lookup for each table of the schema. It does not dump, publish or clear the cache.

The workflow records scope before waiting for dump results. It then publishes serving definitions before it enqueues publishers. Publishers run in parallel across schemas.

When reconciliation adds or removes a foreign table, the workflow requests a PostgREST schema reload after every publisher finishes. The database first waits until every standby replayed the change. A new snapshot alone reloads nothing.

## Queues

Workers register seven queues at startup. `LISTEN_QUEUES` selects which queues a worker consumes.

| Queue       | Concurrency                                                                                       |
| ----------- | ------------------------------------------------------------------------------------------------- |
| `sync`      | `SYNC_QUEUE_CONCURRENCY` across workers.                                                          |
| `dump`      | `DUMP_QUEUE_WORKER_CONCURRENCY` per worker, with the optional `DUMP_QUEUE_RATE_LIMIT` rate limit. |
| `publish`   | One workflow per schema partition, shared by publication and maintenance.                         |
| `proxy`     | DBOS default concurrency.                                                                         |
| `provision` | One workflow across workers.                                                                      |
| `control`   | DBOS default concurrency.                                                                         |
| `schedules` | One workflow across workers.                                                                      |

Queue registration preserves existing queue settings. A changed registration does not overwrite the settings of an existing queue.

## Sequences

### Dump task

A dump worker writes one scratch file for each selection in its task.

The [dump step](../sync.md#3-dump) shows the flow.

**Other paths**

- DBOS retries retryable extraction errors within `DUMP_QUEUE_MAX_ATTEMPTS`. Non-retryable errors stop the step immediately. See [Queues](#queues).
- A final error records an extraction failure and returns every task output path as failed. See [Run log](#run-log).

### Schema publication

The read, write, commit and progress steps repeat for each eligible table. Maintenance follows the table commits.

```mermaid
{{#include ../diagrams/sync-publish-sequence.mmd}}
```

**Other paths**

- A catalog lock conflict retries the commit step within `DUCKLAKE_COMMIT_MAX_ATTEMPTS`, with `DUCKLAKE_COMMIT_RETRY_SECONDS` between attempts. See [Publication](#publication).
- A publication without a snapshot skips maintenance. A maintenance error does not fail publication. See [Snapshot retention](#snapshot-retention).

### Configuration changes

A schema edit commits with its queued workflows. Provisioning and proxy reload use independent queues.

```mermaid
{{#include ../diagrams/sync-config-change-sequence.mmd}}
```

**Other paths**

- Table deletions queue `cleanup_tables`. It shares the `provision` queue with `provision_schemas`. See [Configuration](console.md#configuration-tables).
- Schema additions and removals also queue `reconcile_schedules`. See [Schedules and maintenance](#schedules-and-maintenance).
- `reload_proxy` requires `PROXY_ADMIN_URL` and waits for standby replay before contacting every proxy pod. See [Table settings](proxy.md#table-settings).

### Schedules and maintenance

Worker startup queues schedule reconciliation. Schema schedules start sync runs, and the maintenance schedule queues each schema through the shared publish queue.

```mermaid
{{#include ../diagrams/sync-schedule-sequence.mmd}}
```

**Other paths**

- Scheduled maintenance skips removed schemas and uninitialized catalogs. See [Snapshot retention](#snapshot-retention).
- Each schema shares one publish queue partition between publication and maintenance. See [Queues](#queues).
- A scheduled maintenance failure does not fail workflows for other schemas. See [Workflows](#workflows) and [Schedule controls](../console.md#schedules).

## Run log

The workflow requires its sync metric checkpoints. A failure to record a metric fails the related workflow, so operators never treat an unobserved run as successful.

The shared `sync.log` module configures worker logging and preserves workflow, schema and table context. The `LOG_LEVEL` setting controls severity.

Each workflow writes its log lines to a DBOS stream, and the console shows the lines of every workflow of a run in one list. A line carries the schema and the table of its workflow, so the console filters by table.

A dump task writes these lines:

| Line                        | Fields                                                                               |
| --------------------------- | ------------------------------------------------------------------------------------ |
| `Dump started`              | `task_id`                                                                            |
| `Extraction started`        | `task_id`, `paths`                                                                   |
| `Source described`          | `task_id`, `columns`                                                                 |
| `Partition written`         | `task_id`, `path`, `partition_number`, `partition_count`, `rows`, `bytes`, `seconds` |
| `Extraction attempt failed` | `task_id`, `error`. It is a warning, and each retry of the step writes one.          |
| `Extraction completed`      | `task_id`                                                                            |
| `Dump completed`            | `task_id`, `status`, `failed_paths`                                                  |
| `Extraction cancelled`      | `task_id`                                                                            |

Publication and maintenance write these lines:

| Line                             | Fields                                                                                     |
| -------------------------------- | ------------------------------------------------------------------------------------------ |
| `Publish started`                | `run_id`                                                                                   |
| `DuckLake commit started`        | `failed_paths`                                                                             |
| `Table published`                | The table name in the log context.                                                         |
| `DuckLake commit completed`      | `published_tables`, `failed_paths`, and `snapshot_id` when publication creates a snapshot. |
| `Publish completed`              | `run_id`, `published_tables`                                                               |
| `DuckLake maintenance started`   | The schema name in the log context.                                                        |
| `DuckLake maintenance completed` | `snapshot_id`                                                                              |
| `DuckLake maintenance failed`    | `run_id`, `error`, when maintenance after publication fails.                               |

## Publication

Each publish task handles one schema and commits each eligible table separately. The queue serializes tasks within a schema, but one worker can execute tasks for several schemas concurrently. It uses DuckDB with the DuckLake extension.

- **One writer for each schema:** publishing is parallel across schemas and sequential within each schema. One `publish` queue serves all schemas, and the schema name is its partition key. A new schema needs no new queue.
- **Files first:** the writer writes the Parquet files before it commits the snapshot.
- **State after each table:** the writer saves the signature of a table right after the commit of that table. A failed publish keeps the tables that committed, and the next run skips them.
- **Retry:** a commit retries while another writer owns the catalog lock. `DUCKLAKE_COMMIT_MAX_ATTEMPTS` and `DUCKLAKE_COMMIT_RETRY_SECONDS` set the limit.
- **Maintenance:** it runs after publication and at minutes 0 and 30 through the existing publish queue. Publication and scheduled maintenance share each schema's writer partition. One maintenance workflow runs at a time for each schema. A maintenance workflow that waits behind a publication workflow starts when that workflow ends. Scheduled maintenance skips removed schemas and uninitialized catalogs. DBOS records scheduled failures independently, so other catalogs can continue. A publication-time maintenance error does not stop the sync run.
- **Retention:** `ducklake.maxSnapshots` defaults to five snapshots per schema catalog. `ducklake.snapshotExpiration` also expires snapshots older than seven days. The current snapshot remains. The CNPG backups cover the catalogs.

See [DuckLake read path](database.md#ducklake-read-path) for how a catalog reaches the readers.

## Snapshot retention

DuckLake maintenance enforces both a count cap and an age cap for each schema catalog. Defaults are `ducklake.maxSnapshots: 5` and `ducklake.snapshotExpiration: 7d`.

Maintenance expires a snapshot when it exceeds either limit, except the current snapshot. Compaction and rewriting run first, so their commits count toward the cap too. Five snapshots means five DuckLake commits, not five sync runs. A busy sync can consume that history window.

Maintenance runs after publication and at minutes 0 and 30 through the internal `ducklake-maintenance` DBOS schedule. Scheduled maintenance shares each schema's publish queue partition, so it cannot overlap publication for that schema. It skips removed schemas and uninitialized catalogs. User-managed sync schedules and the PostgreSQL cleanup CronJob run independently.

The cap applies after successful maintenance, not after every individual commit. Existing catalogs can exceed it before maintenance runs. Expiration uses the actual retained snapshot list, not differences between snapshot IDs. Physical-file cleanup keeps its existing age policy, so metadata expiration does not guarantee immediate disk savings.

Set `ducklake.maxSnapshots` in the `pg_data_proxy_duckdb` configuration under `dataProxy.plugins` to override the count cap with a positive integer. Keep a larger value when change-feed consumers need a longer window. A count cap can shorten time travel below seven days. Expired snapshots and cursors return 404. Rebuild consumer state from current data before obtaining a new cursor.

## Partitions

A `full` table creates one dump task. A partitioned table creates one extraction task for each batch of contiguous changed partitions. Each batch writes one Parquet file. See [Dump batches](topology.md#dump-batches).

| Source type       | `n`       | `__NULL__`                        |
| ----------------- | --------- | --------------------------------- |
| Time partitioned  | Supported | Ignored                           |
| Range partitioned | Rejected  | Synced as the remainder partition |

The planner rejects `__UNPARTITIONED__`.

## DuckLake partitioning and encryption

DuckLake partitioning follows the source partition column by default only for a time partitioned source. An integer range source gives the table no partitioning. The column can have a different value in every row, and DuckLake makes one partition for each value. A table can set its own partitioning with transforms such as:

```json
"ducklake": {
  "partitioning": [
    { "column": "event_time", "transform": "month" },
    { "column": "unit_id", "transform": "bucket", "buckets": 16 }
  ]
}
```

An integer range table of a few gigabytes needs no partition key, because the batches of a run are contiguous key ranges. Set a `bucket` transform only for a table with hundreds of files. Never use `identity` on a column with a different value in each row. See [the measured layouts](ducklake.md#partition-key-of-an-integer-range-table).

Changing a table transform triggers a full table rewrite before the writer publishes the new layout. Configure encryption only under the schema-level `ducklake.encrypted` setting. The engine rejects table-level encryption, because DuckLake encryption is catalog scoped.

## Schema evolution

Before publication, the writer compares the incoming Parquet schema with the existing DuckLake table. The source schema is authoritative. The writer adds new columns, drops removed columns and sends type changes directly to DuckDB. DuckDB rejects a change when its cast is invalid.

A rename appears as removal of the old column and addition of a new column. The writer does not enforce a lossless-promotion policy. Review source schema changes before a sync, especially removals and type changes. Inserts use column names rather than column positions.

## Catalog lifecycle

The sync workers write the catalog as `ops` through the primary, and every PostgreSQL pod reads it as `duckdb` from its own instance. The file layout follows the configured catalog path and schema data prefix. See [DuckLake storage](database.md#ducklake-storage) and [DuckLake read path](database.md#ducklake-read-path).

## Schema initialization

The provision job creates the role that reads the metadata of each configured schema, and then the schema. Goose[^goose] creates `access.policies`, `access.audit`, their row-level security policies and their triggers. The job does not create application data tables in PostgreSQL. The sync workflow publishes foreign tables through `data_proxy.publish`.

Application table names are PostgreSQL foreign tables with native API column types.

## Read backends

The table's `backends` list controls reads independently of ingestion.
Entries on the same backend share one request. Each entry receives disjoint include and exclude selections.

```json
{
  "name": "project.dataset.events",
  "strategy": "partitioned",
  "backends": [
    { "backend": "duckdb", "source": "ducklake" },
    { "backend": "crm", "reference": "events" }
  ]
}
```

The owner must register custom backends before a request uses them. A disabled or unavailable selected backend fails the whole request.
The DuckDB extension validates source names against `backends.duckdb__sources`.
See the [backend guide](backends.md).

## Adding a source

A source is responsible for synchronization ingestion. It validates references, creates DuckDB scan expressions, reports modification and partition state, caches external clients and declares DuckDB extensions.

Register the source in `sync/src/sync/sources/registry.py`.

Each configured schema selects exactly one named connection through `config.schemas.connection`.
The deployment document maps that name to the registered adapter type, non-secret settings and optional credential directory.
The registry currently implements only BigQuery. A new connection name does not add an adapter.
Keep credentials in Secret mounts or use workload identity. See [Named connections](../k8s.md#named-connections).

The schema connection controls ingestion only. It does not automatically become a read backend.

## Scaling and access

KEDA reads the length of the DBOS queues in the application database and scales the sync workers. The sync ServiceAccount can read pods and CronJobs, and it can create and watch Jobs, in its namespace. When the Swagger UI is on, it can also read and patch one ConfigMap, the schema list of that page. It has no other rights. The workflow recovery needs the pod list, the provision step needs the CronJob and the Jobs, and the step `publish_swagger_schemas` needs the ConfigMap.

## Release and recovery

The Cocogitto[^cocogitto] pre-bump hook runs `.github/workflows/scripts/prepare-chart-release.nu` for a chart release. The script compares `sync/src/sync/` with the latest `helm-v*` tag. A source change raises the major number of `DBOS_APPLICATION_VERSION` and `sync.dbos.applicationVersion`.

A release with no change there keeps the version, so any new pod continues the workflows of a dead pod. A new version leaves the queued workflows of the old version to the old pods.

Raise the version by hand for a change outside that folder that alters a workflow.

Each worker marks its own version as the latest when it starts. DBOS gives the workflows without a version, such as the ones that the database triggers queue, only to the latest version. A release or a rollback therefore takes over those workflows, and no operator has to promote the version by hand.

## Control workflows

The resources `syncs.run` and `syncs.schedule` validate action arguments before calling private permission and scope helpers. They run as the owner, so the helpers must enforce permissions and workflow state before queuing work.

Workers execute control workflows through DBOS. `LISTEN_QUEUES` restricts which queues a worker consumes. The console test stack uses a worker for `control,schedules`, so browser tests execute controls without starting data syncs.

## Waiting work

## Queues

Queues separate the work and determine when workers can start it. The [Sync page](../console.md#runs-and-schedules) shows queued and active work.

| Queue       | Work                                                               |
| ----------- | ------------------------------------------------------------------ |
| `sync`      | Coordinates complete runs.                                         |
| `dump`      | Extracts rows into temporary files.                                |
| `publish`   | Publishes data and maintains each schema's catalog.                |
| `provision` | Prepares schemas and removes deleted tables.                       |
| `proxy`     | Refreshes the proxy settings after configuration or grant changes. |
| `control`   | Cancels, resumes or repeats runs and changes schedules.            |
| `schedules` | Reconciles schedules and requests periodic maintenance.            |

A waiting run has not failed. Workers can already be busy, or a schema writer can still own its queue slot. If work stays queued, ask an operator to check worker availability.

[^cocogitto]: <https://docs.cocogitto.io/>
[^goose]: <https://github.com/pressly/goose>

## Related pages

[DuckLake tuning](ducklake.md), [SQL templates](sql.md)
