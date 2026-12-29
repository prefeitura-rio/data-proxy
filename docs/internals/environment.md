# Environment Variables

**Read this when** you set or search a variable of the proxy, the sync worker or a plugin.

| Job | Code |
| --- | --- |
| Sync settings | `sync/src/sync/settings.py` |
| Proxy settings | `proxy/src/proxy/schemas/definitions/config.lua`, `chart/files/config/nginx.conf` |
| Chart mapping | `chart/templates/_proxy.tpl`, `chart/templates/deployment-sync.yaml` |

> **Watch out**
> - Chart values override application defaults. Read the Default column with that rule in mind.
> - nginx removes every variable that has no `env` directive.


Application defaults apply outside Helm. Helm sets the same values through the chart templates. The Default column contains the default of the application. A row names the chart value where the chart sets another one. The worker does not print a password or a key. It stops at start if a required variable is missing.

## Which page owns which setting

| Setting group | Owner page |
| --- | --- |
| Proxy variables (`PROXY_*`) | This page, and [Proxy](proxy.md) for the loading rules |
| Sync, DBOS and queue variables | This page, and [Sync](sync.md) |
| DuckDB memory and spill | [DuckLake tuning](ducklake.md) |
| Chart values | [Chart](chart.md) |
| Scaling | [Topology](topology.md) |

## Connections

| Variable | Default | Meaning |
| --- | --- | --- |
| `PG_DATABASE_URL` | required | PostgreSQL data source name (DSN) for the target database. |
| `REDIS_WRITE` | `redis://localhost:6379/0` | Redis address for cache writes. |
| `DBOS_SYSTEM_DATABASE_URL` | required | DBOS system database address. |
| `PLUGINS_CONFIG_DIR` | `/plugins` | Directory of the backend plugin and worker configuration files `data-proxy.json` and `sync.json`. |

## Plugin configuration

Backend plugin and worker settings live in two JSON files in `PLUGINS_CONFIG_DIR`.
`data-proxy.json` maps backend plugin names to configurations. The chart writes `sync.duckdb` into the fixed `duckdb` entry of `sync.json`. Sync has no installable plugins.

| File | Entry | Fields |
| --- | --- | --- |
| `data-proxy.json` | `pg_data_proxy_duckdb` | `maxMemory`, `threads`, `secrets`, `ducklake`, `sources` |
| `sync.json` | `duckdb` | `memoryLimit`, `threads`, `tempDirectory`, `tempVolume`, `sources` |

The runtime ignores unknown backend plugin names. The files contain non-secret data only. Credentials come from Secrets, never from these files.
The chart renders both files in the `<release>-plugins` ConfigMap. See [Plugin configuration files](chart.md#plugin-configuration-files).

A connection under `sources` in `data-proxy.json` has this shape:

```json
{"test":{"type":"bigquery","settings":{},"credentials":{"existingSecret":"source-test"}}}
```

Each connection selects an adapter type, non-secret settings and an optional credential Secret.
When `credentials.existingSecret` is not empty, the runtime reads `key.json` from `/sources/<name>`. Otherwise the adapter uses workload identity.
Multiple named connections can select `bigquery` with separate identities. BigQuery is the only implemented adapter and currently accepts empty settings only.

Schema documents require `projects.<project>.schemas.<schema>.connection`, such as `"test"`. They do not accept schema-level `source` or `settings`.
See [Named connections](../k8s.md#named-connections) for Secret mounts and plugin values.

## Local BigQuery emulator

Local cluster tooling uses `BIGQUERY_EMULATOR_HOST` for readiness and `BIGQUERY_EMULATOR_PORT` for its TLS endpoint.
The Nix service supplies both values, `BIGQUERY_EMULATOR_CREDENTIALS` for its generated service-account key, and its CA bundle.
The credential file has `type: service_account`.
The Nix service also supplies its own plugin configuration directory.

The emulator connection there sets the internal `credentialsDirectory` field to the emulator state path. This local override replaces the `/sources/<name>` convention. The chart never renders it.
These variables do not redirect application API endpoints. The local CoreDNS configuration performs that routing.
The `trustedCa.existingSecret` chart value installs the bundle at the system trust path for the Python and DuckDB clients.

## S3 and DuckLake

These variables set the object store and the DuckLake catalogs.

| Variable | Default | Meaning |
| --- | --- | --- |
| `S3_BUCKET` | `test-bucket` | SeaweedFS/S3 bucket for scratch and DuckLake data. |
| `S3_ENDPOINT` | `localhost:8333` | S3 endpoint host and port. |
| `S3_REGION` | `us-east-1` | S3 region name. |
| `S3_USE_SSL` | `false` | Use TLS for S3. |
| `S3_ACCESS_KEY` | required | S3 access key. |
| `S3_SECRET_KEY` | required | S3 secret key. |
| `S3_SCRATCH_PREFIX` | `tmp` | The folder of the temporary extraction Parquet files. The sync worker deletes everything under it when a run ends, so each install that shares a bucket needs its own. The chart sets it with `s3.scratchPrefix`. |
| `S3_IDENTITIES` | `false` | Delete the S3 identities of schemas that the console no longer lists (the step `cleanup_s3_credentials`). The chart turns it on with `console.storage.perSchemaIdentities`. |
| `DUCKLAKE_CATALOG_URL` | required | Connection URI of the catalog database, with the `ops` role. The chart builds it from the password Secret of `ops`. Each schema writes to its own metadata schema. |
| `DUCKLAKE_COMMIT_MAX_ATTEMPTS` | `60` | How many times the commit and the maintenance of a schema retry while another writer owns the catalog lock. |
| `DUCKLAKE_COMMIT_RETRY_SECONDS` | `1.0` | Seconds between two of those retries. |

The DuckLake settings are the `ducklake` fields `catalogPath`, `targetFileSize`, `snapshotExpiration`, `maxSnapshots`, `maxCompactedFiles` and `rewriteDeleteThreshold` of the `pg_data_proxy_duckdb` entry. See [Plugin configuration](#plugin-configuration).
For GCS bucket bootstrap, `s3.bootstrap.credentials.existingSecret` mounts a separate identity at `/s3-bootstrap-credentials/key.json`.
Only bootstrap uses `GOOGLE_APPLICATION_CREDENTIALS` for that file. Source adapters select credentials through their named connection instead.

## DBOS

These variables set the DBOS application and its system database.

| Variable | Default | Meaning |
| --- | --- | --- |
| `DBOS_APPLICATION_NAME` | `data-proxy-sync` | DBOS application name. |
| `DBOS_APPLICATION_VERSION` | `9.0.0` | DBOS application version. |
| `DBOS_SHUTDOWN_TIMEOUT_SECONDS` | `300` | Seconds that a worker waits for its running workflows after SIGTERM. The chart gives the pod 30 more seconds. |
| `DBOS_SYSTEM_SCHEMA` | `dbos` | DBOS metadata schema. |

## Sync queues and schedule

These variables set the first values of the DBOS queues and of the sync schedule, and the limits of a sync run.

| Variable | Default | Meaning |
| --- | --- | --- |
| `SYNC_SCHEDULE` | `0 2 * * *` | The cron of the DBOS schedule that a new schema gets. DBOS names the schedule `sync-<schema>`. The console changes the cron of a schedule later. |
| `SYNC_QUEUE_CONCURRENCY` | `1` | Initial sync workflow concurrency. |
| `LISTEN_QUEUES` | empty | Queue names, separated by commas, that this worker listens to. Empty means every queue. An unknown name stops the worker. |
| `SYNC_RUN_TIMEOUT_SECONDS` | `3600` | Maximum duration of one sync run. |
| `MAX_REMOVALS` | `10` | Most tables, or most S3 identities, that one step removes. A larger removal fails and names what it would delete. |
| `SYNC_STEP_MAX_ATTEMPTS` | `3` | Retry attempts for transient steps. |
| `DUMP_QUEUE_WORKER_CONCURRENCY` | `2` | Initial dump worker concurrency. |
| `DUMP_QUEUE_RATE_LIMIT` | `0` | Initial dump tasks per minute. `0` turns the limit off. |
| `DUMP_BATCH_BYTES` | `268435456` | Logical size of the source data of one dump task. The planner joins contiguous changed partitions into one query and one file up to this size. |
| `DUMP_QUEUE_MAX_ATTEMPTS` | `3` | Dump workflow retry attempts. |

The engine creates the queues and the schedule when they do not exist, and never overwrites them. These values are only the first ones, because a restart keeps the stored values. The console reads queue settings and can edit, pause or resume schedules. It does not edit queues. See [Control a run and a schedule](../console.md#runs-and-schedules) for what a schedule allows.

## Observability

These variables set the log level and the OpenTelemetry Protocol (OTLP) endpoints for the logs, the traces and the metrics of the sync workers.

| Variable | Default | Meaning |
| --- | --- | --- |
| `LOG_LEVEL` | `INFO` | Log level of the sync workers: `DEBUG`, `INFO`, `WARNING`, `ERROR` or `CRITICAL`. |
| `OTLP_LOGS_ENDPOINT` | unset | OTLP logs endpoint. |
| `OTLP_TRACES_ENDPOINT` | unset | OTLP traces endpoint. |
| `OTLP_METRICS_ENDPOINT` | unset | OTLP metrics endpoint. |

See [Proxy variables](environment.md#proxy-variables) for the variables of the roles and of the OpenResty proxy.

## Proxy variables

These variables set the roles of the serving layer, the link from the sync workers to the proxy and the settings of the OpenResty proxy. [Environment Variables](environment.md) has the variables of the other components.

### Auth and proxy

These variables set the PostgreSQL roles of the serving layer and the settings that connect the sync workers to the proxy and the provision job.

| Variable | Default | Meaning |
| --- | --- | --- |
| `AUTH_ANON_ROLE` | `anon` | Unauthenticated PostgreSQL role. |
| `AUTH_USER_ROLE` | `dp_api` | The baseline PostgreSQL role. Every role of `rbac.json` is a member of it. The chart sets it with `auth.userRole`. |
| `AUTH_SERVING_ROLE` | `serving` | The login of the serving layer: PostgREST, PgDog and the recovery Deployment. |
| `PROXY_CACHE_REDIS_DB` | `1` | Redis database for cached proxy responses. |
| `PROXY_ADMIN_URL` | unset | Address of the reload endpoint of the proxy, for example `http://data-proxy-proxy-admin:8081/reload`. The sync workers resolve its host to every proxy pod and send each one a reload request. Without this value, workers send no reload requests. The chart sets it. |
| `SWAGGER_SCHEMAS_CONFIGMAP` | unset | Name of the ConfigMap with the schema list of the Swagger UI page. A sync worker writes the schemas of the console into it. The chart sets it when `swaggerUi.enabled` is true. Unset, the worker skips the step. |
| `PROVISION_CRONJOB` | unset | Name of the suspended `provision` CronJob. A sync worker makes a Job from it when a schema changes and at the start of every sync run. The chart sets it. Unset, the worker skips the step. |
| `PROVISION_TIMEOUT_SECONDS` | `600` | How long the worker waits for the provision Job. |

### OpenResty proxy

The Helm chart sets these variables on the proxy Deployment. The proxy reads them at startup and uses the documented defaults when optional values are absent.

A missing required value or an invalid value prevents startup. The error names the setting.

| Variable | Default | Meaning |
| --- | --- | --- |
| `PROXY_CACHE_TTL` | `300` | Default cache lifetime in seconds, `0` or more. A table in the configuration can set its own `cache_ttl`. |
| `PROXY_MAX_BODY` | `262144` | Largest response body in bytes that the proxy stores. `0` means no limit. |
| `PROXY_REDIS_HOST` | required | Redis host for the cache. The operator provides one stable endpoint. Give nginx a name with a dot, such as `valkey.<namespace>.svc.cluster.local`, because its resolver does not use the search domains. The chart adds the namespace to a name with no dot. |
| `PROXY_REDIS_PORT` | `6379` | Redis port for the cache, from `1` to `65535`. |
| `PROXY_REDIS_DATABASE` | `1` | Redis database for cached responses, `0` or more. |
| `PROXY_REDIS_PASSWORD` | unset | Redis password. Omit it for no login. |
| `PROXY_POSTGREST` | required | Base address of the PostgREST service. |
| `PROXY_MAX_INFLIGHT` | `0` | Most requests that wait for PostgREST at the same time in one proxy pod. More get a `503` with `Retry-After`. `0` means no limit. The chart sets `32`. |
| `PROXY_CONFIG_URL` | unset | Address of the configuration function of PostgREST, for example `http://postgrest:3000/rpc/current`. The proxy sends the profile `config` and the JSON query `{"view":"proxy"}` with it. With this address, the proxy reads table settings from PostgREST. The chart sets it. |
| `PROXY_CONFIG_REFRESH_SECONDS` | `60` | Seconds between two checks of PostgREST for a new document. The check is a safety net: the sync workers also call the reload endpoint immediately after a change. |

## Console variables

The console server reads these variables. The chart sets them from its values. See [Console and notebooks](../k8s.md#console-and-notebooks) for the values.

| Variable | Contains |
| --- | --- |
| `OIDC_ISSUER` | The address of the identity provider. |
| `OIDC_CLIENT_ID`, `OIDC_CLIENT_SECRET` | A confidential client with the redirect URI `<origin>/console/auth/callback`. |
| `COOKIE_SECRET` | The secret that seals the cookie. |
| `KEYS_SECRET` | Optional. The secret that seals the storage keys of the schemas. Without it, the console derives one from `COOKIE_SECRET`. A new value, or a new `COOKIE_SECRET` while this one is unset, makes the console create new keys at the next grant. The chart reads it from the key `KEYS_SECRET` of the console Secret. |
| `POSTGREST_URL` | The address of PostgREST. |
| `ORIGIN` | The public origin of the API host, with no path. The server compares the `Origin` header of every change with it. The server sets the `Secure` flag on its cookies when it starts with `https`. |
| `PROTOCOL_HEADER` | The header that contains the scheme to the Node adapter, `x-forwarded-proto` behind the gateway. Without it, the adapter assumes `https` and refuses every form post from an `http` site. |
| `NOTEBOOK_ORIGIN`, `CATALOG_URL`, `S3_ENDPOINT`, `S3_BUCKET`, `S3_ACCESS_KEY`, `S3_SECRET_KEY` | The query tab. Without these values, the tab reports missing configuration. `S3_REGION` is optional. `NOTEBOOK_ORIGIN` must be another origin than `ORIGIN`, and the console answers every request with an error when both match. |
| `GRANT_TTL_SECONDS` | Optional. The lifetime of the signed links in seconds. The default is 300. The page renews a grant at 80% of it. |
| `S3_ADMIN_ACCESS_KEY`, `S3_ADMIN_SECRET_KEY`, `S3_IAM_ENDPOINT` | Optional. They enable one storage identity for each schema. The IAM endpoint is the storage endpoint by default. |

## Local cluster routing

A TCP relay outside Kubernetes connects the Podman network to the native host process. The relay does not terminate TLS.
CoreDNS routes the normal BigQuery, Storage Read and OAuth hostnames to that endpoint.

Local Secrets contain a generated service-account key and the emulator CA bundle. Production deployments use source credentials from their named connections.

## Related pages

[Chart](chart.md), [Proxy](proxy.md), [Sync](sync.md)
