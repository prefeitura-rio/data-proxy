# Helm Chart

**Read this when** you change a deployment value, add a pod or debug an install Job.

| Job | Code |
| --- | --- |
| Default values and schema | `chart/values.yaml`, `chart/values.schema.json` |
| Workloads | `chart/templates/deployment-*.yaml`, `chart/templates/cluster-cnpg.yaml` |
| Shared template helpers | `chart/templates/_*.tpl` |
| Install and on-demand Jobs | `chart/templates/jobs.yaml`, `chart/templates/_jobs.tpl` |
| Job scripts | `chart/files/scripts/*.nu`, `chart/files/scripts/lib.nu` |

> **Watch out**
> - A Helm overlay that sets `dataProxy.plugins` replaces the whole list. Copy the defaults first.
> - Edit `values.yaml` and `values.schema.json` together. The schema rejects unknown keys.


The Helm chart deploys Data Proxy: the CloudNativePG (CNPG) cluster, PgDog, PostgREST, the proxy, the sync workers, the console and the notebooks.

## Objects

The chart creates these main objects. Each name starts with the release name.

| Object | Kind | Purpose |
| --- | --- | --- |
| The release name | CNPG `Cluster` | The PostgreSQL primary and standbys. |
| `-proxy`, `-postgrest`, `-pgdog` | Deployment | The serving layer. KEDA scales the proxy and PostgREST. |
| `-sync` | Deployment | The sync workers. KEDA scales them. |
| `-recovery` | Deployment | Recovers the DBOS workflows that a dead sync pod left behind. |
| `-console`, `-notebooks` | Deployment | The console and the notebook site. |
| `-swagger-ui` | Deployment | The Swagger UI of the API. |
| `-swagger-ui-schemas` | ConfigMap | The schema list of the Swagger UI. A sync worker keeps it current. |
| `-plugins` | ConfigMap | The non-secret backend plugin and worker configuration files `data-proxy.json` and `sync.json`. |
| `-migrate-db`, `-provision` | Job | The install Jobs of [Initialization](../k8s.md). `provision` also has a suspended CronJob of the same name. |
| `-s3-bootstrap` | Job | Creates the S3 bucket or waits for it. |
| `-backup`, `-maintenance` | CronJob | The access policy backup and the database maintenance. Maintenance also deletes the DBOS workflows that finished, and the errors that the sync recorded, more than `jobs.maintenance.workflowRetentionDays` days ago (90 by default). |
| `-duckdb` | PersistentVolumeClaim | The shared volume of the DuckDB secrets. |

## Plugin values

`dataProxy.plugins` contains `{name, image, config}` entries and requires `pg_data_proxy_duckdb`.
`sync.duckdb` configures the built-in DuckDB worker. Sync has no installable plugins.
Helm values overlays replace the complete `dataProxy.plugins` list. Retain required entries and their configuration when applying an overlay.

Backend fields belong to the named entry's `config` object. Worker fields belong directly to `sync.duckdb`.
`[]` in backend value paths means the named entry, not every plugin.

| Configuration owner | Configuration field | Purpose |
| --- | --- | --- |
| `dataProxy.plugins`, `pg_data_proxy_duckdb` | `maxMemory`, `threads` | DuckDB limits per PostgreSQL backend. |
| `dataProxy.plugins`, `pg_data_proxy_duckdb` | `secrets.storage` | Persistent DuckDB secret volume size, StorageClass and access mode. |
| `dataProxy.plugins`, `pg_data_proxy_duckdb` | `ducklake` | Catalog path, file size, retention and compaction. `readerSecret` names the Secret of the catalog reader. |
| `dataProxy.plugins`, `pg_data_proxy_duckdb` | `sources` | Connection-name map containing `type`, `settings` and optional `credentials.existingSecret`. |
| `sync.duckdb` | `memoryLimit`, `threads`, `tempDirectory`, `tempVolume` | DuckDB limits and spill storage per worker connection. |
| `sync.duckdb` | `sources` | Connection names whose credentials workers mount. An empty list selects all connections. |

### Plugin configuration files

The chart renders the ConfigMap `<release>-plugins` with two keys. `data-proxy.json` maps each backend plugin name to its configuration.
`sync.json` contains the fixed `duckdb` entry from `sync.duckdb`. This file layout does not provide sync plugin support.

| Key | Chart value | Runtime entry |
| --- | --- | --- |
| `data-proxy.json` | `dataProxy.plugins` | `pg_data_proxy_duckdb` with `maxMemory`, `threads`, `secrets`, `ducklake` and `sources` |
| `sync.json` | `sync.duckdb` | `duckdb` with `memoryLimit`, `threads`, `tempDirectory`, `tempVolume` and `sources` |

The chart mounts the ConfigMap read-only at `/plugins` and sets `PLUGINS_CONFIG_DIR=/plugins`. It mounts the directory in sync workers, provisioning jobs and the CNPG pods that read the files.
The chart copies each backend plugin configuration unchanged. A backend plugin that the runtime does not know stays in the file, and the runtime ignores it.
The generic rendering does not read DuckDB keys. The chart keeps DuckDB resources, such as the secret volume and the credential mounts, in DuckDB-named templates.

The ConfigMap contains non-secret data only. Put credentials in Kubernetes Secrets and refer to them by name, such as `credentials.existingSecret` or `ducklake.readerSecret`.
`ducklake.readerSecret` names an existing Secret with `username: duckdb` and a `password` key. An empty value makes the chart generate that Secret once and keep it on upgrades.

The chart requires `pg_data_proxy_duckdb` because the current application needs it. Sync uses its built-in DuckDB engine. No second engine exists.

A connection in `sources` contains `type`, `settings` and an optional `credentials.existingSecret`. The runtime derives the credential directory `/sources/<name>` only when `existingSecret` is not empty. The chart mounts the Secret at that directory.
Without a Secret, the adapter uses workload identity.
See [Named connections](../k8s.md#named-connections) for configuration and identity boundaries.

## Proxy

Configure the OpenResty caching proxy under `proxy`. Values include `cacheTtl`, `cacheRedisDb`, `maxCacheBodyBytes`, `maxInflight` and `configRefreshSeconds`.

The chart passes these values to the proxy Deployment as `PROXY_*` environment variables. `chart/templates/_proxy.tpl` derives `PROXY_CONFIG_URL` from the PostgREST service address. The proxy connects to Redis directly. See [Proxy](proxy.md) for request flow and cache behavior.

## Serving values

These values tune the serving layer. The defaults are in [`chart/values.yaml`](https://github.com/prefeitura-rio/data-proxy/blob/main/chart/values.yaml). The columns of the tables are the value, its default and what it does.

### PostgREST

| Value | Default | Effect |
| --- | --- | --- |
| `postgrest.maxRows` | `1000` | The most rows that PostgREST returns for one request. PostgreSQL computes aggregates before PostgREST applies this limit. |
| `postgrest.aggregatesEnabled` | `true` | Allows `avg()`, `count()`, `max()`, `min()` and `sum()` in `select`. |
| `postgrest.dbPool` | `24` | The backend connections that each PostgREST pod opens. |
| `postgrest.dbPoolAcquisitionTimeout` | `3` | Seconds that a request waits for a backend connection before it fails. |
| `postgrest.dbPoolMaxIdleTime` | `300` | Seconds before PostgREST closes an idle backend connection. |
| `postgrest.preStopSleepSeconds` | `5` | Seconds that a stopping pod waits before it closes its port. The mesh needs this time to stop sending requests. |
| `postgrest.jwksUri` | empty | The address of the JSON Web Key Set (JWKS) that checks the JSON Web Token (JWT) signature. |
| `postgrest.jwtSecret` | empty | A shared HS256 secret. When set, it replaces `jwksUri`. |
| `postgrest.proxyUri` | empty | The public address that PostgREST and the Swagger UI show in the API description. |

### PgDog and Redis

| Value | Default | Effect |
| --- | --- | --- |
| `pgdog.poolSize` | `24` | The connections that one PgDog pod opens to the primary, and as many to the standbys. Keep `pgdog.replicas` × `poolSize` well below `max_connections`. |
| `dataProxy.plugins[].config.maxMemory` | `1GB` | The memory of each DuckDB backend of PostgreSQL. One heavy read took about 1.4 GiB, and six of them stopped a standby with a 6Gi limit. In the worst case, `pgdog.poolSize` × 1.4 GiB must fit `cnpg.resources.limits.memory`. |
| `redis.host`, `redis.port` | required, `6379` | The Redis address that the proxy uses for its cache. A host name with no dot gets the namespace of the release, because nginx does not use the search domains of the pod. |
| `redis.writeKey`, `redis.passwordKey` | `REDIS_WRITE`, `REDIS_PASSWORD` | The key names in the Secret `redis.existingSecret` that the sync workers read. |
| `redis.writerAddress` | `redis-writer:6379` | The address that the chart writes into the Redis Secret. It makes the Secret only when `redis.existingSecret` is empty. |

Swagger UI uses privilege-filtered OpenAPI. Supply a token to see the operations available to that caller.

### Trusted CA bundle

`trustedCa.existingSecret` defaults to an empty string. Set it to a Secret containing `ca-certificates.crt` for a custom trust bundle.
The chart mounts that file in sync workers, jobs and PostgreSQL instances at the default system bundle path.
It also sets `SSL_CERT_FILE`, `REQUESTS_CA_BUNDLE` and `GRPC_DEFAULT_SSL_ROOTS_FILE_PATH`.
The default configuration leaves system trust unchanged. Include public roots when other services require them.

### Proxy, mesh and service account

| Value | Default | Effect |
| --- | --- | --- |
| `proxy.largeClientHeaderBuffers` | `4 64k` | The number and size of the buffers for a large request header, as in the nginx directive `large_client_header_buffers`. |
| `ingress.sidecarInject` | `true` | Adds the Istio sidecar label to the console and notebooks pods. |
| `serviceAccount.create`, `serviceAccount.name` | `true`, `data-proxy` | Makes the ServiceAccount of the sync pods, or names an existing one. |
| `serviceAccount.annotations` | empty | Annotations for the ServiceAccount, such as the Workload Identity annotation for BigQuery. |

## Versioning

Images and the chart have separate versions. CI publishes six production images with the short commit hash. PostgreSQL tags add the prefix `18-`.

The PostgreSQL image contains the core plugin. The DuckDB backend has its own image. Nix also builds a separate k6[^k6] image for tests.

A chart release pins the newest tag of each image in `chart/values.yaml`. A released chart does not use `latest` for a repository image.

The chart version comes from the Conventional Commits since the previous release. A `feat` raises the minor version, a `fix` raises the patch version and a `!` raises the major version. Do not change `chart/Chart.yaml` by hand.

---

## Database initialization and readiness

The migration Job updates the application and catalog databases. Provisioning then prepares the configured schemas and access roles before workers start.

The [Install](../k8s.md#install) page shows the order. [Initialization internals](database.md#initialization-internals) shows the Job sequence.

| Job | Waits for | Work |
| --- | --- | --- |
| `migrate-db` | PostgreSQL and the initial service roles. | Applies database schema updates. |
| `provision` | Database updates and object storage. | Prepares configured schemas and refreshes the served schema list. |

A new setup has no configured schemas or tables. Add them through the API, Terraform or console. Provisioning reads the database configuration.

Provisioning first reconciles the complete connection map through `config.provision_connections` and `backends.duckdb__provision_connections` in one transaction.
Only the owner can provision connections. A referenced connection cannot disappear or change its adapter type.
See [named connection constraints](migrations.md#named-connection-constraints) for database conversion requirements.

Adding or removing a schema also requests provisioning. Removal deletes its stored copy, not its source data. See [Configuration](../console.md#remove-a-table-or-a-schema).

### Maintenance and worker startup

Set `sync.replicas: 0` to stop sync workers and recovery pods and pause the sync KEDA ScaledObject at zero. Restore a positive value to resume recovery and normal autoscaling.

Sync and recovery init containers wait for successful `migrate-db` and `provision` Jobs from the current Helm revision. Successful Jobs from an earlier revision never release a new worker. Native Kubernetes waits have bounded timeouts. Pending or failed Jobs keep workers stopped.

A startup gate controls new workers only. It never stops workers from an older release.

## Run a Job on demand

`provision` exists twice. One is a Job named by the release revision, which Helm runs on every install and upgrade. The other is a suspended CronJob, `<release>-provision`.

A suspended CronJob does not run on a clock. It provides the template for requested Jobs:

| Context | Who creates the Job | What runs |
| --- | --- | --- |
| Install and upgrade | Helm | The per-revision Jobs for every configured schema. |
| An editor adds or removes a schema in the console | The sync worker after a configuration change. | `provision`: pending creation and removal. |
| The start of every sync run | The sync worker, with the same call | `provision`. A lost event or a drift heals here. |
| An operator, after a failed run | A person | `provision`. |

The one-line command for a person:

```bash
kubectl -n data-proxy create job --from=cronjob/<release>-provision provision-by-hand
```

The sync ServiceAccount may read CronJobs, create Jobs, and get, list and watch Jobs in its namespace. The startup waits use these read permissions.

The PostgREST Deployment uses an HTTP readiness probe on `/`. The probe fails before PostgREST serves its configured schema.

## Job scripts

Developer commands live in `scripts/`. Helm Jobs ship their own library and commands under `chart/files/scripts/`. Each command is an executable script that does one thing, and `wait.nu` groups the waits.

Imports must stay inside the files that each deployment has. Chart scripts keep no SQL. They call migration functions with bound psql variables, as [SQL templates](sql.md#sql-ownership) describes.

## Storage identities
The chart makes a read-only identity next to the admin identity of the S3 secret, in the keys `S3_READER_ACCESS_KEY` and `S3_READER_SECRET_KEY`, and in `seaweedfs_s3_config`. The bootstrap migration creates the signer login, and its password is in the Secret `<release>-signer`.

With per-schema identities, the console creates credentials through the storage IAM endpoint and seals their secrets in `signer.keys`. Without IAM credentials, signing uses the default credential. Its storage policy determines access. No `schemaCredentials` Secret field configures per-schema isolation.

[^k6]: <https://grafana.com/docs/k6/latest/>

## Related pages

[Topology](topology.md), [Environment](environment.md), [Images](images.md)
