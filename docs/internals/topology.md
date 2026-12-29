# Topology

**Read this when** you debug a failure, size a release or ask where a request goes.

| Job | Code |
| --- | --- |
| Cluster and pooler | `chart/templates/cluster-cnpg.yaml`, `chart/templates/configmap-pgdog.yaml` |
| Scaling | `chart/templates/scaledobjects.yaml`, `chart/templates/_scaling.tpl` |
| Disruption budgets | `chart/templates/pdbs.yaml` |


This page shows what the chart deploys, how the pods connect and how each workload scales. Read it to understand a failure or to size a release. The chart always deploys the same pieces:

| Part       | Role                                                                                                                             |
| ---------- | -------------------------------------------------------------------------------------------------------------------------------- |
| PostgreSQL | One CloudNativePG (CNPG) Cluster with a primary and at least one standby. `cnpg.autoscaling` adds standbys under load. CNPG promotes a standby on failure. |
| PgDog      | A pooler in front of PostgreSQL. It sends read-only transactions to the standbys and every other transaction to the primary. It runs `pgdog.replicas` pods (two by default), and no scaler. |
| PostgREST  | One Deployment that connects to PgDog. `postgrest.autoscaling` scales it.                                                        |
| Proxy      | Sends every request to PostgREST.                                                                                                |

Requests reach the proxy through the gateway, then pass through PostgREST and PgDog to PostgreSQL. Sync workers write catalogs and Parquet files.

```mermaid
{{#include ../diagrams/deployment-topology.mmd}}
```

## Connection routing

> **Watch out:** the `LISTEN` connection of PostgREST always goes to the primary. A `GET` goes to a standby. Do not expect all traffic to follow one path.

| Traffic | Goes to | Why |
| --- | --- | --- |
| A read-only transaction (each `GET`) | A standby, through the `-ro` Service | Reads spread over the standbys. |
| Any other transaction (a write or a function call) | The primary, through the `-rw` Service | Only the primary accepts writes. |
| The `LISTEN` connection of PostgREST | The primary | PgDog never gives a read/write session, so PostgREST connects to the `-rw` Service itself. |
| A read while no standby can serve | The primary | The read still succeeds. |

PostgREST starts a read-only transaction for each `GET`, and a read/write transaction for each write and each function call. PgDog reads that option from the `BEGIN`. A `GET` goes to a standby, and a write goes to the primary. With one instance, or while no standby can serve, PgDog reads from the primary.

PgDog pools transactions, so many PostgREST connections share a few PostgreSQL backends. The pool uses the `serving` login from the `<release>-pgdog-users` Secret.

PgDog finds the standbys through the `-ro` Service of the cluster, so it sees them as one host. Kubernetes picks the standby for each new connection. PgDog closes a server connection after about one hour, so a new standby takes its share within that time.

The lag of a standby works like this:

- CNPG takes a standby that is more than `cnpg.maxReplicaLag` behind out of the `-ro` Service until it catches up.
- After a pod change, CNPG updates the standbys first, then switches the primary to a standby (`cnpg.primaryUpdateMethod`).
- A standby that stops answering leaves the Service within about six seconds.
- PgDog reads the log position of each database every second. It bans a standby that is more than 16 MiB behind (`ban_replica_lag_bytes`) until the standby catches up. An idle primary has lag 0.
- A pool that cannot connect, or that keeps a read waiting for more than 20 seconds (`checkout_timeout`), gets no requests for 10 seconds. The next read goes to the primary.

The PostgREST connection address lists PgDog first and the `-rw` Service second. PostgREST asks for a read/write session for its `LISTEN` connection. PgDog never gives one, so the listener connects to the primary. A `NOTIFY` on the primary then reaches PostgREST.

A read can reach a standby before that standby replays the preceding write.
Use the write response with `Prefer: return=representation` when the caller needs the changed rows immediately.

Only the primary keeps state. A scaled-down standby loses its volume.

Kubernetes Event-driven Autoscaling (KEDA) sets the count of every workload except PgDog. Helm sets only `pgdog.replicas`, because each extra PgDog pod opens its own pools and adds connections to PostgreSQL. Helm never sets `replicas` or `instances` on any other workload, so an upgrade cannot conflict with a scaler.

Default scaling:

| Workload | Default trigger | Minimum | Maximum | Wait before scale-down |
| --- | --- | --- | --- | --- |
| Cluster (CNPG instances) | Active PostgREST sessions per instance. The target comes from the CPU limit and the DuckDB threads. | 2 | 6 | 300 s |
| PostgREST | CPU at 70% and memory at 90% of the request. | 1 | 6 | 300 s |
| Proxy | CPU at 70% of the request. | 1 | 6 | 300 s |
| Sync workers | The count of active DBOS workflows. See [KEDA Scaling](topology.md#keda-scaling). | 3 | 15 | 60 s |
| PgDog | None. Helm sets `pgdog.replicas`. | 2 | 2 | Not applicable |
| Redis | None, unless you supply custom triggers. | Not applicable | Not applicable | Not applicable |

Set `triggers` in an `autoscaling` block to replace a default. KEDA cannot scale a CNPG resource on CPU, because the resource has no pod selector.

Notes for the cluster:

- Every instance has the same `cnpg.resources`.
- The chart raises the instance floor to 2 (one primary and one standby). Raise it more with `cnpg.autoscaling.minReplicaCount`.
- Replication is asynchronous, so a changed access policy can reach a standby a moment later. To make `access.policies` writes wait for a standby, set `cnpg.postgresql.synchronous` (for example `{method: any, number: 1, dataDurability: preferred}`) after the cluster reaches at least two instances. CNPG rejects it on one instance, so it cannot be a default. A trigger then uses `remote_apply` for access policy writes only.
- The DuckDB secrets (the S3 secret `s3`, and the catalog secrets `ducklake_catalog_pg` and `ducklake_catalog`) are files in `/duckdb/secrets` on the shared `<release>-duckdb` volume. The chart creates the volume when `secrets.storage.storageClass` in the `pg_data_proxy_duckdb` configuration under `dataProxy.plugins` names a StorageClass. Set it before you serve data, because the console adds schemas after the install and the chart cannot know them. Every instance mounts that folder at `~/.duckdb/stored_secrets`, and only the primary writes it. The catalogs are not on this volume: they live in the `ducklake` database, and every standby gets its own copy through replication. After the first upgrade that adds a secret, run `helm upgrade` once more so `provision` writes it to the volume.
- Each PostgreSQL backend starts its own DuckDB. It attaches the catalog on its first aggregate, which takes about 160 ms. PgDog keeps a server connection for one hour. A backend then serves many requests at 10 to 15 ms each.
- DuckDB reads the S3 secret once for each PostgreSQL backend. When the S3 keys change, `helm upgrade` rolls PgDog and the PostgREST pods, so every backend reloads the secret.

Redis has no autoscaler. The proxy needs `redis.host`, and the chart fails to render without it. [Helm Chart](../k8s.md) lists the Redis values.

## KEDA Scaling

Kubernetes Event-driven Autoscaling (KEDA) scales the DBOS sync Deployment from the DBOS system database. The `publish` queue partitions work by schema. Each schema runs one publication task at a time.

```mermaid
{{#include ../diagrams/scaling-triggers.mmd}}
```

KEDA also scales PostgREST, the proxy and the CloudNativePG (CNPG) standbys. [Topology](topology.md) describes how.

```yaml
triggers:
  - type: postgresql
    metadata:
      connectionFromEnv: DBOS_SYSTEM_DATABASE_URL
      query: >-
        SELECT ceil(COUNT(*)::decimal / 16) FROM dbos.workflow_status
        WHERE application_name = 'data-proxy-sync'
        AND status IN ('PENDING', 'ENQUEUED', 'DELAYED', 'RUNNING');
      targetQueryValue: "1.1"
      activationTargetQueryValue: "5"
```

`connectionFromEnv` reads `DBOS_SYSTEM_DATABASE_URL`. The query counts pending, queued, delayed and running DBOS workflows for the sync application.

### Orchestrator and dump workers

These Helm values set the scale and the concurrency of the sync workers. The table gives the default of each value.

| Value | Helm default | Meaning |
| --- | --- | --- |
| `sync.autoscaling.minReplicaCount` | `3` | Minimum active sync replicas. |
| `sync.autoscaling.maxReplicaCount` | `15` | Maximum sync replicas. |
| `sync.autoscaling.pollingInterval` | `30` | Seconds between KEDA checks. |
| `sync.autoscaling.cooldownPeriod` | `60` | Seconds before scale-down. |
| `sync.autoscaling.targetQueryValue` | `"1.1"` | Target query value. |
| `sync.autoscaling.activationTargetQueryValue` | `"5"` | Activation threshold. |
| `sync.dumpQueueWorkerConcurrency` | `2` | Dump concurrency per sync process. |
| `dataProxy.plugins[].config.secrets.storage` | see values | Shared DuckDB secret volume. Select the entry named `pg_data_proxy_duckdb`. |
| `sync.dumpBatchBytes` | `268435456` | Logical size of the source data of one dump task. |
| `sync.dumpStepMaxAttempts` | `3` | Dump workflow retry attempts. |

### Dump concurrency

A worker takes small batches: two dumps at a time. KEDA adds pods when more dumps wait. Each dump and each publish opens a DuckDB connection, so the concurrency sets how much memory a pod needs. For the memory and spill values, see [DuckDB Memory and Spill](ducklake.md#duckdb-memory-and-spill).

The queue stores its limits when it starts for the first time, and a restart keeps them. A change of `sync.dumpQueueWorkerConcurrency` therefore changes only a new installation. To change an installed queue, update the row in the system database. The workers read the row again within seconds, so they need no restart.

```sql
UPDATE dbos.queues SET worker_concurrency = 2 WHERE name = 'dump';
```

### Dump batches

A BigQuery table can have thousands of small partitions. One query for each partition makes a run slow, because the delay of a query is longer than the work. The planner joins contiguous changed partitions into one task with one query and one file, until the batch has `sync.dumpBatchBytes` of logical data. An unchanged partition ends a batch, so a batch never reaches rows that the run keeps. A batch is the unit of a failure: if its dump fails, every partition of the batch fails together. The dump queue runs the batches of one table at the same time.

The planner orders partitions by their integer id, so a range with a negative start batches in key order. A partition with no reported size forms a batch of its own, because the planner cannot tell how large it is.

An out-of-memory error in the commit step points first to the partitioning of the DuckLake table. See [DuckLake partitioning and encryption](sync.md#ducklake-partitioning-and-encryption).

### Catalogs

The DBOS sync workers write the catalogs in the `ducklake` database, through the primary. PostgreSQL replication copies them to every standby.

Publishing remains parallel across schemas because each schema has a separate metadata schema in the catalog database. The publish queue has partition concurrency one, with the schema name as its partition key. Publication and scheduled maintenance share that partition. Different schema partitions can execute concurrently on the same worker.

### Disruption budgets

The chart keeps one pod of PgDog available during a node drain. It does the same for PostgREST and the proxy when their `autoscaling.minReplicaCount` is 2 or more. A budget on a workload that can run as one pod would block every drain.

### Configuration

This example shows the Helm values that set the schedule, the retries and the KEDA scaling of the sync workers.

```yaml
sync:
  schedule: "0 2 * * *"
  dumpStepMaxAttempts: 3
  dumpQueueWorkerConcurrency: 2
  autoscaling:
    minReplicaCount: 3
    maxReplicaCount: 15
    pollingInterval: 30
    cooldownPeriod: 60
    targetQueryValue: "1.1"
    activationTargetQueryValue: "5"
```

DBOS deduplicates the scheduled workflow across orchestrator replicas. The sync Deployment never scales below `minReplicaCount`, so a new schedule always reaches a worker. The chart does not set `idleReplicaCount`, because KEDA supports only `0` for it and any other value makes KEDA and the HPA fight.

## Related pages

[Chart](chart.md), [Metrics](metrics.md), [Backups](backups.md)
