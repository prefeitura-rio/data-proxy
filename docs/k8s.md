# Kubernetes

The Helm chart deploys the API, sync workers, console, notebooks and their database services.
Use this page to install a release and select deployment settings.
See the [chart reference](internals/chart.md) for detailed values and implementation.

## Prerequisites

Install [KEDA](https://keda.sh/docs/latest/deploy/). Install Istio when `ingress.enabled` is `true`. Install the CloudNativePG operator 1.26 or newer, because the cluster uses `probes.readiness.type` and `maximumLag`. Select operator versions that support the chart values you use.

## Required settings

Prepare `values.yaml` for your deployment:

| Setting                                         | What to provide                                                                                  |
| ----------------------------------------------- | ------------------------------------------------------------------------------------------------ |
| `redis.host`                                    | A reachable Redis-compatible service. The chart requires this value.                             |
| `s3.endpoint`, `s3.bucket`, `s3.existingSecret` | Object storage and the Secret containing its credentials.                                        |
| `cnpg.storage`                                  | Database storage size and StorageClass for your cluster.                                         |
| `ingress.host`                                  | The public API and console host, when ingress is enabled.                                        |
| Identity provider settings                      | The issuer, audience, verification keys and console client credentials. See [Tokens](tokens.md). |
| Named source connections                        | Adapter types and separate credentials or workload identity for source access. See [Named connections](#named-connections). |

Keep secrets in Kubernetes Secrets or your secret-management system, not in committed values files.
The [chart reference](internals/chart.md) and [environment reference](internals/environment.md) describe detailed settings.

## Named connections

Configure connections in the `sources` map of the `pg_data_proxy_duckdb` entry in `dataProxy.plugins`.
Each map key names a connection. Its `type` selects an adapter, not an identity.
Several connections can use the same adapter with separate identities. BigQuery is the only implemented adapter.

This example shows the `config.sources` value for a connection named `test`:

```yaml
sources:
  test:
    type: bigquery
    settings: {}
    credentials:
      existingSecret: source-test
```

The Secret must contain `key.json`. The chart mounts it at `/sources/test/key.json`.
Omit `credentials.existingSecret` to use workload identity instead. BigQuery currently accepts no adapter settings, so keep `settings` empty.
Keep credential content outside values files and configuration exports.
The chart stores `sources` in a ConfigMap, so it must contain no credential content.

Helm replaces lists rather than merging their entries. Copy the complete `dataProxy.plugins` list from the chart defaults before changing a plugin's configuration.
`dataProxy.plugins` entries contain `name`, `image` and `config`. The list must include `pg_data_proxy_duckdb`.
`sync.duckdb` configures the built-in worker. Sync has no installable plugins.

The PostgreSQL plugin configuration owns `maxMemory`, `threads`, `secrets.storage`, `ducklake` and the named `sources` map.

Set `ducklake.readerSecret` to the name of an existing Secret with the keys `username` and `password` for the catalog reader. Leave it empty and the chart generates the Secret.
`sync.duckdb` contains `memoryLimit`, `threads`, `tempDirectory`, `tempVolume` and a `sources` list.
That list selects connection credential mounts for workers. An empty list selects all connections.
See [plugin values](internals/chart.md#plugin-values) for the configuration fields.

Schemas select a required connection name, such as `"connection": "test"`, through the console or configuration API.
The read-only `config.connections` registry exposes names and adapter types, not settings or credentials.
Connections and schemas have independent names. Neither a schema name nor an adapter type supplies a default connection.
See [Configure through the API](security.md#configure-through-the-api) for a schema example.

## Storage bootstrap identity

For GCS bucket bootstrap, set `s3.bootstrap.credentials.existingSecret` to a separate Secret containing `key.json`.
The bootstrap container reads `/s3-bootstrap-credentials/key.json`. It does not use source connection credentials.
Grant this identity only the storage permissions that bootstrap requires. Keep source-reading permissions on the source identities.

## Install

```bash
helm install data-proxy \
  oci://ghcr.io/prefeitura-rio/charts/data-proxy \
  --version <chart-version> \
  --values values.yaml
```

See [`chart/values.yaml`](https://github.com/prefeitura-rio/data-proxy/blob/main/chart/values.yaml) for all values.

## Images

The chart pins repository images in `chart/values.yaml`. Released chart values do not use `latest` for Data Proxy images.

## Authentication

Select database role names in Helm. Configure data access through the API, console or Terraform, not through Helm.

```yaml
auth:
  anonRole: anon
  userRole: dp_api
  servingRole: serving
  jwtRoleClaim: $.role
```

### Roles and token claims

| Setting                     | Meaning in this example                                                                                             |
| --------------------------- | ------------------------------------------------------------------------------------------------------------------- |
| `auth.anonRole: anon`       | Database role for requests without a selected token role. It grants no anonymous access to application data.        |
| `auth.userRole: dp_api`     | Baseline database role for shared grants. It does not automatically assign `dp_api` to every authenticated request. |
| `auth.servingRole: serving` | Database login that PostgREST uses. It switches to the request role. Do not use `serving` as a token role.          |
| `auth.jwtRoleClaim: $.role` | PostgREST reads the request role from the token's top-level `role` claim.                                           |

## Database storage

CloudNativePG (CNPG) creates one retained PostgreSQL PersistentVolumeClaim (PVC) per instance. Configure the size under `cnpg.storage.size`. Kubernetes does not support PVC size reduction. Remove retained PVCs only as a separate destructive operation.

SeaweedFS stores Parquet data in its own configured storage. The PostgreSQL database uses pg_duckdb to read Parquet. pg_duckdb is an extension, not a separate database service.

## Initialization

Installation applies database migrations and provisions configured schemas before new workers start.
A fresh database has no schemas or tables. Add them through the console, API or Terraform.

```mermaid
{{#include diagrams/startup-overview.mmd}}
```

A failed migration or provisioning job blocks new workers. Existing workers from an earlier release can continue until you stop them.
See [startup details](internals/chart.md#database-initialization-and-readiness) when installation does not complete.

Converting existing schema `source` and `settings` rows requires explicit connection definitions and a connection mapping for every schema.
See [Named connection constraints](internals/migrations.md#named-connection-constraints). The migration never infers connection names.

## Rollback

The database Job applies only the forward step. Deploying an older chart does not reverse database changes or restore a previous API contract.

Before a rollback, stop incompatible writers and test the plan against a restored copy of the database. Do not delete grants or audit history to force a downgrade. Use a compatible release or a reviewed database restore that preserves the required history. See [Backups](internals/backups.md).

## Ingress

The API and console share one host. Notebooks need a separate origin.

```mermaid
{{#include diagrams/ingress-paths.mmd}}
```

## Console and notebooks

`console.enabled` deploys both the web console and the notebook site. Each has a Deployment and a Service.
Configure notebooks under `console.notebooks`. They have no separate enabled switch.

The console answers on the `/console` path of `ingress.host`, the host of the API. The notebooks have their own host. A notebook is code that a user can edit, so it must never share an origin with the console.

Both use the image `console.image`, and the notebooks Deployment starts it with another command.

| Value                                                                                               | Contains                                                                                                                                                                                                                   |
| --------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `ingress.host`, `ingress.scheme`                                                                    | The public origin of the API, the docs and the console.                                                                                                                                                                    |
| `console.oidc.issuer`, `console.oidc.clientId`, `console.oidc.clientSecret`                         | The confidential client of the identity provider. `console.oidc.existingSecret` names a Secret with `OIDC_CLIENT_SECRET` and `COOKIE_SECRET` instead.                                                                      |
| `console.storage.endpoint`                                                                          | The storage endpoint that the signed links use. The browser must reach it. The notebook policy allows only this host.                                                                                                      |
| `console.storage.existingSecret`                                                                    | A Secret with `accessKey` and `secretKey` for default signing. Without it, the console uses the read-only credential of the chart.                                                                                         |
| `console.notebooks.host`                                                                                    | The public host of the notebooks. It uses `ingress.scheme`.                                                                                                                                                                |
| `console.resources`, `console.notebooks.resources`                                                          | The resource requests and limits of the two Deployments.                                                                                                                                                                   |
| `s3.bootstrap.corsOrigins`                                                                          | The origins that the cross-origin resource sharing (CORS) rule of the bucket allows. Set it to the notebook origin. The bootstrap Job sets the rule through the S3 API, and it skips a GCS endpoint.                       |
| `console.storage.perSchemaIdentities`, `console.storage.adminSecret`, `console.storage.iamEndpoint` | One storage identity for each schema, made by the console with the admin credential of `adminSecret` or of the S3 secret of the chart. SeaweedFS needs the flag `-s3.iam.readOnly=false` (`seaweedfs.allInOne.extraArgs`). |
| `auth.signerRole`                                                                                   | The login that the console uses to read the catalog.                                                                                                                                                                       |

## Istio ingress

Set `ingress.enabled` to create the VirtualService. Set `ingress.auth.enabled` to create JSON Web Token (JWT) authentication and authorization resources. Create the configured Gateway before installing the chart.

The values `ingress.retries.attempts`, `perTryTimeout` and `retryOn` set the retries of the gateway. Do not put `503` in `retryOn`. The proxy answers `503` with `Retry-After` when it sheds a request, because too many requests wait for PostgREST. A retry sends the same request again and adds load to a system that is already full. The proxy already retries PostgREST itself, so use `reset,connect-failure`.

## Scaling

KEDA scales PostgreSQL standbys, PostgREST, the proxy and sync workers. PgDog uses the fixed `pgdog.replicas` setting.
Set the minimum, maximum and triggers under each workload's `autoscaling` values. Keep enough capacity for expected traffic.
See [topology and scaling](internals/topology.md) for defaults, queue limits and capacity diagnosis.

## Worker scaling settings

This example shows the Helm values that set the schedule, the retries and the KEDA scaling of the sync workers.

```yaml
sync:
  schedule: "0 2 * * *"
  dumpStepMaxAttempts: 3
  dumpQueueWorkerConcurrency: 2
  # DBOS workers use the shared data-proxy-duckdb PVC.
  autoscaling:
    minReplicaCount: 3
    maxReplicaCount: 15
    pollingInterval: 30
    cooldownPeriod: 60
    targetQueryValue: "1.1"
    activationTargetQueryValue: "5"
```

## Resource limits

Set CPU and memory requests and limits for your workload. Leave memory for concurrent database connections and sync tasks.
Enable spill storage when sync data can exceed available memory.
See [DuckLake tuning](internals/ducklake.md) before changing memory, threads or file layout.

## Pods

The default container settings drop all Linux capabilities and forbid privilege escalation. Pods use the default seccomp profile and require a non-root user. Swagger UI overrides the non-root and capability defaults, as the table shows. The chart sets a numeric user for each container, because Kubernetes cannot check a user that has only a name.

| Component          | User  | Read-only root file system | Reason for a difference                                                                                                                           |
| ------------------ | ----- | -------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------- |
| Console, notebooks | 1000  | Yes                        |                                                                                                                                                   |
| PostgREST, PgDog   | 1000  | Yes                        |                                                                                                                                                   |
| Proxy              | 10001 | Yes                        | nginx writes the file with its process number and its temporary files to `/tmp`, an `emptyDir` volume.                                            |
| Sync worker        | 10001 | No                         | DuckDB and Python write to the home folder.                                                                                                       |
| Jobs image         | 1000  | No                         | Nushell writes its history and its settings to the home folder.                                                                                   |
| Swagger UI         | root  | No                         | nginx writes its settings and its cache, and then it runs the workers as its own user. The container keeps only the capabilities that this needs. |

The values `securityContext.pod` and `securityContext.container` have the defaults. The values `securityContext.components.<name>` replace a default for one component. An init container of a pod uses the settings of its own image, so a `wait-for-postgres` step runs as the user of the Jobs image.

## Network policies

The chart does not render a network policy by default. Set `networkPolicy.enabled` to `true` to limit the traffic that comes into the pods. Your network plugin must enforce policies. The policies do not limit the traffic that leaves a pod.

| Pods                           | Port                | Allowed sources           |
| ------------------------------ | ------------------- | ------------------------- |
| Proxy                          | 8080                | The Istio ingress gateway |
| Proxy                          | 8081 (admin)        | The sync workers          |
| PostgREST                      | 3000                | The proxy and the console |
| PostgREST                      | metrics port        | The monitoring namespace  |
| PgDog                          | 6432                | PostgREST                 |
| PgDog                          | 9090 (metrics)      | The monitoring namespace  |
| Swagger UI, console, notebooks | The port of the pod | The Istio ingress gateway |

Three values set the sources:

- `networkPolicy.gatewayNamespace` is the namespace of the gateway pods. The default is `istio-ingress`.
- `networkPolicy.monitoringNamespace` is the namespace that reads the metrics. An empty value opens no metrics port.
- `networkPolicy.extraPeers` is a list of more peers for the proxy and PostgREST. Add the pods of a load test here.

Redis and PostgreSQL are outside these network policies. The chart creates the CNPG Cluster, but these policies do not protect its pods. Configure their network access separately.

## Image verification

CI signs each image that it pushes with a keyless cosign signature. It also attaches a provenance record and a software bill of materials. To check a signature, run:

```bash
cosign verify ghcr.io/prefeitura-rio/data-proxy-sync:<tag> \
  --certificate-identity-regexp 'https://github.com/prefeitura-rio/data-proxy/.github/workflows/ci.yaml@.*' \
  --certificate-oidc-issuer https://token.actions.githubusercontent.com
```

## Backups and recovery

A source sync cannot reconstruct configuration, grants, audit history, storage keys or workflow state. Protect these before upgrades.
Enable `jobs.backup.enabled` for configuration and access-policy dumps, and `cnpg.backup.enabled` for whole-database backups.
Keep backups outside the application storage and verify them before recovery. The table dumps do not contain the whole database.

Restore into a separate database or cluster, compare the result, and preserve the original until verification succeeds.
Never change the PostgreSQL image to another major version in place.
Use the [backup and recovery procedures](internals/backups.md) for setup, restore order, upgrades and maintenance precautions.

## Monitoring

Watch failed sync runs, worker memory, serving latency, database replication lag and backup success.
Configure the metrics destination through Helm and restrict access to monitoring endpoints.
The [metrics reference](internals/metrics.md) lists metrics, logs, scraping settings and diagnostic queries.
