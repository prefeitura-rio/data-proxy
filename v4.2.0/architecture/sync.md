# Sync layer

The sync layer copies the tables of the source into DuckLake. It also keeps the PostgreSQL views, the cache and the proxy settings in step with the data. The layer is a set of DBOS workflows. [Sync](../sync.md) describes its configuration.

DBOS and PostgreSQL own workflow progress and orchestration state. Redis remains a cache. Workflow decisions stay deterministic during replay, and DBOS steps contain external I/O. Recovery uses DBOS checkpoints rather than a parallel progress tracker.

The source adapter owns access to its backend. Shared workflow code coordinates adapter contracts instead of issuing backend-specific queries. Each concurrent DuckDB task owns its connection and resource limits. See [DuckDB memory and spill](../operations/duckdb.md) for the connection and row-group budgets.

## Workflows

Each row of the table names one workflow or step, its work and its result.

| Component | Work | Result |
| --- | --- | --- |
| `run_sync` | Plans changed tables and partitions. | Enqueues dump and publish workflows. |
| `dump_task` | Extracts source data. | Writes independent scratch Parquet files. |
| `seed_schemas` | Reconciles the PostgreSQL functions and views of every table in a planned schema, and rebuilds the tables whose stored signature changed. | Returns whether the view set changed. |
| `reconcile_idle_schemas` | Reconciles the PostgreSQL functions and views of the scope when the plan has no change. | Returns whether the view set changed. |
| `publish_schema` | Inserts scratch Parquet into the schema catalog. | The commit creates a snapshot that every instance sees after replication. |
| `apply_ducklake_maintenance` | Runs after publication and through scheduled maintenance. | Merges and rewrites files, expires snapshots, then removes eligible old and orphaned files. |
| `run_maintenance` | Runs every 30 minutes through the internal `ducklake-maintenance` schedule. | Queues maintenance for each configured schema, including idle catalogs. |
| `maintain_schema` | Shares the schema partition of the publish queue. | Checks current configuration and catalog existence before maintenance. |
| `finalize_run` | Clears the scratch objects and the cache. | Keeps the DuckLake data prefix intact. |

A run without a data change still reconciles the views of its scope. Each view stores the signature of its generated definition, so the step rebuilds only a table whose definition changed. This is how a new release reaches a table that didn't change. A run that dumps some tables does the same for every table of its planned schemas, so one run applies a release. The step reads the column types of each table from the source, so each run costs one lookup for each table of the schema. It doesn't dump, publish or clear the cache.

The workflow records scope before waiting for dump results. It then seeds views and functions before it enqueues publishers. Publishers run in parallel across schemas.

When a view is added or removed, the workflow tells PostgREST to reload its schema after every publisher finishes. The database first waits until every standby replayed the change. A new snapshot alone reloads nothing.

## Run log

The shared `sync.log` module configures worker logging and preserves workflow, schema and table context. The `LOG_LEVEL` setting controls severity.

Each workflow writes its log lines to a DBOS stream, and the console shows the lines of every workflow of a run in one list. A line carries the schema and the table of its workflow, so the console filters by table.

A dump task writes these lines:

| Line | Fields |
| --- | --- |
| `Dump started` | `task_id` |
| `Extraction started` | `task_id`, `paths` |
| `Source described` | `task_id`, `columns` |
| `Partition written` | `task_id`, `path`, `partition_number`, `partition_count`, `rows`, `bytes`, `seconds` |
| `Extraction attempt failed` | `task_id`, `error`. It's a warning, and each retry of the step writes one. |
| `Extraction completed`, `Dump completed` | `task_id`, and `status` for the second line. |

A publish writes `Publish started`, `DuckLake commit started`, one `Table published` for each table and `DuckLake commit completed` with `published_tables`, `failed_paths` and `snapshot_id`.

## Scaling and access

KEDA reads the length of the DBOS queues in the application database and scales the sync workers. The sync ServiceAccount can read pods and CronJobs, and it can create and watch Jobs, in its namespace. When the Swagger UI is on, it can also read and patch one ConfigMap, the schema list of that page. It has no other rights. The workflow recovery needs the pod list, the provision step needs the CronJob and the Jobs, and the step `publish_swagger_schemas` needs the ConfigMap.

## Release and recovery

The release raises `DBOS_APPLICATION_VERSION` (`sync.dbos.applicationVersion`) when the code in `sync/src/sync/` changed since the last release. The version starts at `1.0.0`. A hook of `cog.toml` compares that folder with the last `helm-v*` tag. A change raises the major number. A release with no change there keeps the version, so any new pod continues the workflows of a dead pod. A new version leaves the queued workflows of the old version to the old pods. Raise the version by hand for a change outside that folder that alters a workflow.

Each worker marks its own version as the latest when it starts. DBOS gives the workflows without a version, such as the ones that the database triggers queue, only to the latest version. A release or a rollback therefore takes over those workflows, and no operator has to promote the version by hand.

## Sync sequence

The diagram shows one sync run, from the start to the cleanup. It covers provisioning, planning, the dump tasks, the views, publication and the reload of PostgREST.

```mermaid
%% Sync run sequence
sequenceDiagram
  participant t as Trigger
  participant run as run_sync
  participant prov as Provision Job
  participant pg as PostgreSQL
  participant wk as Workers
  participant src as Source
  participant s3 as SeaweedFS
  participant api as PostgREST
  participant r as Redis
  t->>run: start a run
  run->>prov: run Job, wait
  run->>pg: read configuration
  run->>src: plan changed tables
  run->>wk: enqueue dump tasks
  run->>pg: record scope
  par dump tasks
    wk->>src: extract rows
  and
    wk->>s3: write scratch Parquet
  end
  wk-->>run: wait for dump results
  run->>pg: seed views, functions
  run->>wk: enqueue publish tasks
  rect rgba(128, 128, 128, 0.15)
    Note over t,r: For each schema (in parallel)
    wk->>s3: read scratch, write data
    wk->>pg: commit snapshot
    wk->>pg: commit table state
    wk->>pg: maintenance
    pg->>pg: replicate to standbys
  end
  opt views changed
    run->>pg: wait for standbys
    pg-->>api: NOTIFY: reload
  end
  run->>s3: remove scratch objects
  run->>r: count up the cache generation of each schema
```

## DuckLake write path

Each publish task commits one schema. The queue serializes tasks within a schema, but one worker can execute tasks for several schemas concurrently. It uses DuckDB with the DuckLake extension.

```mermaid
%% DuckLake publication sequence
sequenceDiagram
  participant wk as Publish worker
  participant dd as DuckDB (ducklake)
  participant s3 as SeaweedFS
  participant cat as ducklake database
  participant app as Application database
  participant sb as Standby
  wk->>dd: attach the catalog
  dd->>cat: read the metadata
  loop each changed table
    wk->>dd: create or evolve the table, set partitions and sort
    dd->>s3: read scratch Parquet
    dd->>s3: write DuckLake data files
    dd->>cat: commit table changes
    wk->>app: write data_proxy.state
  end
  rect rgba(128, 128, 128, 0.15)
    Note over wk,sb: Reach the readers
    cat->>sb: WAL replication
    sb->>sb: next query sees the snapshot
  end
  opt a snapshot was committed
    wk->>dd: run maintenance
    dd->>s3: merge and rewrite files
    dd->>cat: commit maintenance changes, expire snapshots
    dd->>s3: remove eligible old files
  end
```

- **One writer for each schema:** publishing is parallel across schemas and sequential within each schema. One `publish` queue serves all schemas, and the schema name is its partition key. A new schema needs no new queue.
- **Files first:** the writer writes the Parquet files before it commits the snapshot.
- **State after each table:** the writer saves the signature of a table right after the commit of that table. A failed publish keeps the tables that committed, and the next run skips them.
- **Retry:** a commit retries while the catalog is locked. `DUCKLAKE_COMMIT_MAX_ATTEMPTS` and `DUCKLAKE_COMMIT_RETRY_SECONDS` set the limit.
- **Maintenance:** it runs after publication and at minutes 0 and 30 through the existing publish queue. Publication and scheduled maintenance share each schema's writer partition. One maintenance runs at a time for each schema, and a maintenance that waits behind a long run starts when the run ends. Scheduled maintenance skips removed schemas and uninitialized catalogs. DBOS records scheduled failures independently, so other catalogs can continue. A publication-time maintenance error does not stop the sync run.
- **Retention:** `DUCKLAKE_MAX_SNAPSHOTS` defaults to five snapshots per schema catalog. `DUCKLAKE_SNAPSHOT_EXPIRATION` also expires snapshots older than seven days. The current snapshot remains. The CNPG backups cover the catalogs.

See [DuckLake read path](serving.md#ducklake-read-path) for how a catalog reaches the readers.
