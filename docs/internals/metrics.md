# Metrics

**Read this when** you read a dashboard, add a metric or diagnose capacity.

| Job | Code |
| --- | --- |
| Worker metrics | `sync/src/sync/metrics.py` |
| Proxy logs | `proxy/src/proxy/log.lua` |
| Scaling objects | `chart/templates/scaledobjects.yaml` |
| Load tests | `k6/load.js`, `k6/scenarios/metrics.js` |

> **Watch out**
> - Worker metrics need `OTLP_METRICS_ENDPOINT`. Without it the worker sends none.


Sync workers send their metrics through OpenTelemetry when `OTLP_METRICS_ENDPOINT` contains an address. They use the OpenTelemetry Protocol (OTLP).

## Worker metrics

The sync workers export these Prometheus metrics. The table gives the labels and the meaning of each metric.

| Metric                 | Labels                      | Meaning                                                       |
| ---------------------- | --------------------------- | ------------------------------------------------------------- |
| `dump_tasks_total`     | `table`, `schema`, `status` | Dump tasks. Status: `success` or `error`.                     |
| `publish_tables_total` | `schema`, `status`          | Published tables. Status: `success` or `error`.               |
| `seed_runs_total`      | `schema`, `status`          | Seed runs. Current status: `success`.                         |
| `sync_runs_total`      | `status`                    | Sync runs. Status: `success` or `failure`.                    |

## Proxy logs

The proxy writes one text log line per request, for example `Proxy request completed: method=GET path=/people status=200 source=cache duration_ms=3 bytes=120`.

| Field         | Meaning                                      |
| ------------- | -------------------------------------------- |
| `method`      | HTTP method.                                 |
| `path`        | Request path.                                |
| `status`      | HTTP status.                                 |
| `source`      | `cache` for a cache response, `postgrest` for an upstream response, or `none` without an upstream response. An upstream `X-Source` header overrides this field. |
| `duration_ms` | Request duration in milliseconds.            |
| `bytes`       | Response size.                               |

A request with `source=cache` was a cache hit. A repeated request that always shows another source means that the cache does not store the answer.

The cache is optional, so a Redis failure does not fail a request. The proxy writes `Proxy Redis cache failed: operation=<operation> error=<reason>` at most once every 30 seconds in each worker.
Operations include `connection`, `read`, `encode` and `write`. Alert on these failures to detect cache outages.

Use API response headers for client troubleshooting. Use logs for request analysis. See [Using the API](../using.md#response-source-and-cache).

## PostgREST metrics

PostgREST serves Prometheus metrics at `/metrics` on its admin port, 3001 by default. The pod has the `prometheus.io/*` scrape annotations. Set `postgrest.metrics.enabled` to `false` to turn the admin port off.

The port is open to the pods in the cluster, and `/schema_cache` on it shows the schema structure.

| Metric                          | Meaning                                                                               |
| ------------------------------- | ------------------------------------------------------------------------------------- |
| `pgrst_db_pool_waiting`         | Requests that wait for a database connection. A value above 0 means that the pool is full. |
| `pgrst_db_pool_available`       | Free connections in the pool.                                                         |
| `pgrst_db_pool_timeouts_total`  | Requests that gave up after `dbPoolAcquisitionTimeout` seconds. A rising value means that clients get errors. |

Alert when `pgrst_db_pool_waiting` stays above 0, and when the timeouts counter rises. Both point to a database that needs more capacity, or to a request mix that is too demanding.

## SeaweedFS metrics

The SeaweedFS master and volume pods serve Prometheus metrics on port 9327.

| Metric                                                  | Meaning                                                              |
| ------------------------------------------------------- | -------------------------------------------------------------------- |
| `SeaweedFS_master_volume_layout_writable{collection}`   | Volumes of the collection that accept a write. The bucket is the collection. |
| `SeaweedFS_volumeServer_volumes{collection}`            | Volumes on the volume server. Sum them over the collections.         |
| `SeaweedFS_volumeServer_max_volumes`                    | Volume slots of the volume server. SeaweedFS sets it from the disk size when the chart sets `maxVolumes: 0`. |

When every slot has a volume and no volume accepts a write, each upload fails with HTTP 500. The sync then records `extraction_failed` for every table, and the S3 gateway logs `No writable volumes and no free volumes left`. Deleted bytes that compaction did not remove fill the volumes. Alert before this point.

```promql
sum(SeaweedFS_volumeServer_max_volumes) - sum(SeaweedFS_volumeServer_volumes) < 5
```

```promql
SeaweedFS_master_volume_layout_writable{collection!=""} == 0
```

The first rule fires when fewer than 5 free slots remain. The second rule fires when the collection of the bucket has no writable volume. Use a `for` of 5 minutes on both rules. Raise `seaweedfs.volume.dataDirs[].size` to add slots. Lower `seaweedfs.master.garbageThreshold` to compact sooner.

## Load profile limits

The load test gates a run on latency bounds for the cache and for bounded DuckLake reads. It reports cache hits, heavy DuckLake reads and selective reads. The header of `k6/load.js` lists the bounds, the traffic mix and the flags. [Load tests](tests.md#end-to-end-and-load-tests) shows the commands.

## Capacity diagnosis

> **What can go wrong**
> - High request latency with low PostgreSQL time points to pool waits or queueing, not to slow queries.
> - Local k3d results compare runs only. The load generator and the services share one host.
> - A cache hit and a miss have different latency. Group by `X-Cache` before you compare.

Check these signals during a load run. Compare pool waits with cache-miss latency in the same PostgREST instance.

```sql
SELECT state, wait_event_type, wait_event, count(*)
FROM pg_stat_activity
WHERE usename = 'serving'
GROUP BY state, wait_event_type, wait_event
ORDER BY count(*) DESC;
```

```sql
SELECT calls, round(total_exec_time::numeric / 1000, 1) AS total_seconds,
       round(mean_exec_time::numeric, 1) AS mean_ms,
       left(regexp_replace(query, E'\\s+', ' ', 'g'), 160) AS query
FROM pg_stat_statements
ORDER BY total_exec_time DESC
LIMIT 20;
```

PostgREST and PgDog serve the configured read backends. Use `X-Cache` to distinguish cache hits from misses.
The load test groups latency by cache status and configured workload, not by an inferred storage engine.
High request latency with low PostgreSQL execution time suggests pool waits or request queueing.
Treat local k3d[^k3d] results as a comparison, because the load generator and services share one host.

## Scraping

CloudNativePG (CNPG) exposes metrics on port 9187. SigNoz should scrape the CNPG pod metrics endpoint through its OpenTelemetry Collector. Select CNPG pods by their cluster labels and scrape the named `metrics` port.

The external Redis platform runs the Redis exporter and its metrics endpoint. The data-proxy chart does not deploy Redis metrics resources or Prometheus Operator resources.

PostgREST and nginx use Metrics Server for their default CPU and memory autoscalers. Istio exposes their traffic metrics for custom Prometheus-based Kubernetes Event-driven Autoscaling (KEDA) triggers.

## Queries

These PromQL queries count the dump tasks and the published tables of the sync workers.

```promql
sum by (table, status) (dump_tasks_total)
```

```promql
sum by (schema) (publish_tables_total{status="success"})
  / sum by (schema) (publish_tables_total)
```

[^k3d]: <https://k3d.io/>

## Related pages

[Topology](topology.md), [Environment](environment.md)
