# Initialization

The chart sets up the database storage, runs the initialization Jobs and waits until the database is ready.

## Database storage

CloudNativePG (CNPG) creates one retained PostgreSQL PersistentVolumeClaim (PVC) per instance. Configure the size under `cnpg.storage.size`. Kubernetes doesn't support PVC size reduction. Remove retained PVCs only as a separate destructive operation.

SeaweedFS stores Parquet data in its own configured storage. The PostgreSQL database uses pg_duckdb to read Parquet. pg_duckdb is an extension, not a separate database service.

## Database initialization and readiness

Three Jobs prepare the database, and each one waits for what it needs. A migration contains what changes only when a developer changes it. A Job contains what depends on a secret, on `rbac.toml`, on the schemas of the console or on a sync run.

```mermaid
%% Install Jobs sequence
sequenceDiagram
  participant h as Helm install or upgrade
  participant cfg as configure-db Job
  participant mig as migrate-db Job
  participant prov as provision Job
  participant pg as PostgreSQL primary
  participant pgr as PostgREST
  h->>cfg: start
  cfg->>pg: wait for the writer
  cfg->>pg: request roles
  h->>mig: start
  mig->>pg: wait for the request roles
  mig->>pg: dbos migrate
  mig->>pg: goose up (application and catalog databases)
  cfg->>pg: wait for the rbac schema
  cfg->>pg: DuckDB secrets and the rules of rbac.toml
  h->>prov: start
  prov->>pg: wait for the migrations and the rules
  prov->>pg: fill an empty configuration
  prov->>pg: schemas, access policies, reader roles
  prov->>pg: set pgrst.db_schemas
  opt the schema list changed
    pg->>pgr: NOTIFY after the standbys replay
  end
```

| Job | Waits for | Work |
| --- | --- | --- |
| `configure-db` | Its CNPG writer, and then the `rbac` schema of the migrations. | Runs idempotent SQL with `ON_ERROR_STOP=1`, as `ops`. CNPG owns two roles, `ops` and `duckdb`. The Job creates the request roles first. After the migrations, it writes the persistent DuckDB secrets, which only a superuser may write, loads the rules of `rbac.toml` and installs the recovery procedure. |
| `migrate-db` | The request roles, because its grants name them. | Runs in the sync image. It runs `dbos migrate`, then `goose up` on the application database with `migrations/console/` and on the catalog database with `migrations/ducklake/`. See below. |
| `provision` | The migrations of both databases, and the rules. | Runs on every install and upgrade. See below. |

The migrations make what changes only with the code:

- the extensions `postgis`, `pg_duckdb` and `ltree`
- the `data_proxy` schema: the state tables, the reload functions, the pre-request function and the maintenance procedures
- the `rbac` schema with its functions, and the `config` schema with the configuration tables and the `console` schema with the views and functions of the runs
- the grants to the request roles
- in the catalog database, the table of the sealed keys and the privileges of the catalog reader

`configure-db` keeps what depends on a secret or on `rbac.toml`: the request roles, the rules and the DuckDB secrets. It also keeps the recovery procedure, which takes the application name from the chart.

Goose records each migration in `public.goose_db_version` of its database. Between `-- +goose ENVSUB ON` and `-- +goose ENVSUB OFF`, it fills the role names, such as `${AUTH_USER_ROLE}`, from the Job. Every name is quoted, so a name that isn't set stops the run.

### Released migration history

Migrations 1–19 remain byte-identical to the released files. Migration 19 validates claim names and unit types.
Both released versions 18 and 19 upgrade directly through the canonical migration chain. No preliminary rollback or ledger edits are necessary.
Seventeen unreleased migrations follow:

| Versions | Concern |
| --- | --- |
| 20–21 | Configuration namespace and trigger helpers |
| 22–24 | Physical names, validation and catalog |
| 25–28 | Access storage, typed ranges, policy scopes and audit protections |
| 29–31 | Configuration exports, imports, preview and row rules |
| 32–35 | Sync control, schedules, file access and serving metadata |
| 36 | Project-bound tokens |

Migration 23 retains claim-name validation and removes the old identifier restriction on unit types.
Its Down restores that restriction and rejects incompatible labels without changing them.
Each unreleased migration restores its own predecessor. Full rollback restores the version-19 or version-18 catalog when the data supports that history.

Recreate local databases from earlier branch builds. Their migration versions do not identify the current files.
Never edit the ledger to reuse an old branch database. Released migrations never change.

The migration Job waits for request roles before DBOS and Goose run. Workers and recovery wait for this release's database jobs.
Normal release maintenance still requires backups and coordinated client and worker updates. This repository change does not modify existing deployments.

`provision` also exists as a suspended CronJob, `<release>-provision`, that a Job comes from when a schema changes (see [Run a Job on demand](initialization.md#run-a-job-on-demand)). On install and upgrade, it does these steps:

- It fills an empty configuration once from `sync.config`. Afterward the console controls the configuration.
- For each configured schema, it creates the catalog reader role before the application schema. The application schema marks completed creation, so another run can detect unfinished work.
- It sets `pgrst.db_schemas` on the `serving` login to the data schemas, then `config`, `console` and `access`. The first schema is the default PostgREST profile.
- It reloads PostgREST only when the list changes and restores the previous list if the reload fails.

The database waits until every standby replays the change, then sends a `NOTIFY` on the `pgrst` channel.

Before reconciliation, `provision` renames legacy catalog schemas and reader roles to their physical names. It rereads configuration for up to three passes to handle edits during reconciliation. The initial import uses the administrator role for one transaction, because the Job has no end-user token. The migrations create the shared `access` schema and its policies.

PostgREST serves a schema that an editor adds within seconds. The job removes obsolete schema files first, then the catalog and its reader role, then the application schema. The application schema marks completed removal, so another run can detect unfinished work. See [Console](../console/configuration.md#remove-a-table-or-a-schema).

### Maintenance and worker startup

Set `sync.replicas: 0` to stop sync workers and recovery pods and pause the sync KEDA ScaledObject at zero. Restore a positive value to resume recovery and normal autoscaling.

Sync and recovery init containers wait for successful `configure-db`, `migrate-db` and `provision` Jobs from the current Helm revision. Successful Jobs from an earlier revision never release a new worker. Native Kubernetes waits have bounded timeouts. Pending or failed Jobs keep workers stopped.

For an incompatible upgrade:

1. Block client writes and let existing workflows finish.
2. Stop old workers and recovery before applying database changes. On an older chart, explicitly pause KEDA and scale the deployments to zero.
3. Apply the new chart with `sync.replicas: 0`. Wait for its database Jobs and validate preservation before resuming workers.
4. Restore the intended positive replica value. Wait for the current-revision startup gates and serving rebuild before restoring traffic.

A startup gate controls new workers only. It never stops workers from an older release. Keep deployment reconciliation from restarting old workers during maintenance.

### Project-bound tokens

Migration 36 requires one `project` string and a `schemas` array of short names on authenticated tokens. It does not rewrite grants or audit history. Update issuer mappers and refresh sessions during the same maintenance window. Administrators remain inside their token project. See [Required JWT claims](../security/claims.md).

### Roll back

The migration Job runs Up parts only. Deploying an older chart does not reverse database migrations or restore the previous API contract.

Before an upgrade, verify database backups and review compatibility between migrations, workers, the console, the proxy and external clients. See [Backups](backups.md).

Before a rollback, stop incompatible writers and select a version-specific recovery plan. Test the plan against a restored copy before changing the live database. Use Down migrations only when their data and compatibility requirements allow them.

Migration 25 refuses a downgrade after grant changes. Migration 26 protects range grants and range audit history. Migration 28 refuses rollback when project audit rows exist. Do not delete grants or audit history to force it. Use a compatible release or a reviewed database restore that preserves the required history.

## Run a Job on demand

`configure-db` and `provision` each exist twice. One is a Job named by the release revision, which Helm runs on every install and upgrade. The other is a suspended CronJob, `<release>-configure-db` and `<release>-provision`.

A suspended CronJob never runs on a clock. It contains the pod definition, and both objects get it from one helper, so they can't differ. Something that needs the work creates a Job from the CronJob:

| Context | Who creates the Job | What runs |
| --- | --- | --- |
| Install and upgrade | Helm | The per-revision Jobs, with every schema (`PROVISION_ALL=true`). |
| An editor adds or removes a schema in the console | The sync worker. A trigger on `config.schemas` queues the workflow `provision_schemas`. | `provision`: what's pending and what's removed. |
| The start of every sync run | The sync worker, with the same call | `provision`. A lost event or a drift heals here. |
| An operator, after a change of `rbac.toml` or a failed run | A person | `configure-db` or `provision`. |

The one-line command for a person:

```bash
kubectl -n data-proxy create job --from=cronjob/<release>-provision provision-by-hand
kubectl -n data-proxy create job --from=cronjob/<release>-configure-db configure-db-by-hand
```

The sync ServiceAccount may read CronJobs, create Jobs, and get, list and watch Jobs in its namespace. The startup waits use these read permissions.

The PostgREST Deployment uses an HTTP readiness probe on `/`. It isn't Ready until PostgREST is serving its configured schema.
