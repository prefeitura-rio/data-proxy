# DuckLake tuning

**Read this when** a sync worker runs out of memory or the DuckLake files grow.

| Job | Code |
| --- | --- |
| Chart values | `chart/values.yaml` (`sync.duckdb`) |
| Connection setup | `sync/src/sync/duckdb.py`, `sync/src/sync/ducklake.py` |
| Chart helper | `chart/templates/_duckdb.tpl` |

> **Watch out**
> - `memoryLimit` limits one connection, not the process. Budget for every concurrent connection.


## DuckDB Memory and Spill

These values control memory and disk spill for sync workers. The defaults live in [`chart/values.yaml`](https://github.com/prefeitura-rio/data-proxy/blob/main/chart/values.yaml).

`sync.duckdb` configures the built-in worker. `dataProxy.plugins[]` means the backend entry named `pg_data_proxy_duckdb`.
Workers read these values from `sync.json` in `PLUGINS_CONFIG_DIR`. Helm overlays replace the complete backend plugin list. See [Plugin values](chart.md#plugin-values) before overriding it.
[KEDA Scaling](topology.md#keda-scaling) describes worker scaling.

| Value | Default | Effect |
| --- | --- | --- |
| `sync.duckdb.memoryLimit` | `1GB` | The memory limit of each DuckDB connection. DuckDB spills to disk beyond this limit. |
| `sync.duckdb.threads` | `2` | The processing threads of each DuckDB connection. |
| `sync.duckdb.tempDirectory` | `/tmp/duckdb` | The spill folder. Each connection creates its own folder within it. |
| `sync.duckdb.tempVolume.enabled` | `false` | Mounts a volume at `tempDirectory`. Without a volume, spill uses the container filesystem and node disk. |
| `sync.duckdb.tempVolume.type` | `ephemeral` | Creates a claim for each pod and deletes it with the pod. `emptyDir` uses node disk. |
| `sync.duckdb.tempVolume.size` | `50Gi` | The claim size or the `emptyDir` size limit. |
| `sync.duckdb.tempVolume.storageClassName` | empty | The claim StorageClass. An empty value selects the default StorageClass. |

### Memory

```mermaid
{{#include ../diagrams/duckdb-memory.mmd}}
```

Without explicit limits, DuckDB can use 80% of available memory and every available thread. Concurrent task connections compete for that memory.
Set per-connection limits and leave process headroom to reduce `OOMKilled` failures.

`sync.duckdb.memoryLimit` limits each connection. Each connection needs its own spill folder. Shared spill folders cause file collisions and crashes.
Dump concurrency limits only the dump queue. Publication and scheduled maintenance serialize within each schema partition, not across the worker.
Several schema partitions can use connections on one worker at the same time.

Budget memory for every expected concurrent DuckDB connection, plus Python, extension and query overhead.
Keep that budget below `sync.resources.limits.memory` with headroom. `memoryLimit` does not limit the whole process.
Measure peak memory with the intended number of active schemas.

DuckDB keeps a row group in memory while it writes that group. Wide JSON columns increase this memory requirement.
The dump writes row groups of 10000 rows. Publication uses row groups of 122880 rows with a 32 MB byte limit.
The byte limit bounds the memory of wide tables while narrow tables retain larger row groups.

### Engine and extensions

The sync worker uses DuckDB 2.0.1. PostgreSQL uses pg_duckdb 1.2.2, which embeds the same engine version.
The PostgreSQL image build locks the pg_duckdb release in `devenv.yaml`.

DuckDB uses its native asynchronous I/O defaults. The `threads` setting limits query-processing threads, not asynchronous I/O threads.
Automatic read-ahead shares the engine memory budget. Measure memory, thread counts and latency with concurrent sync tasks and PostgreSQL backends.

The `datasketches` extension comes from the signed Query.Farm repository. The image contains the extension and the repository file with its public signing keys.
The PostgreSQL init container copies those keys into the instance home before DuckDB starts.
Serving requests load the installed extension without network downloads or changes to signature verification.
Each backend loads `httpfs`, `postgres_scanner` and `ducklake` before it attaches a catalog.

Notebooks use DuckDB-WASM 1.32.0. The build pins the Parquet extension version and hash in `console/notebooks/package.nix`.
Keep data inlining and deletion vectors disabled. The notebook reads Parquet data files and separate delete files.

### Reader latency

Each PostgreSQL backend owns a DuckDB engine. Its first data query loads extensions and verifies their signatures.
An open pooled PostgreSQL connection does not initialize DuckDB. Pool growth, recycling and failover can place this work on a request.
Keep signature verification enabled.

A reference workload uses eight CPU cores, one million Parquet rows, an S3 endpoint and authenticated PostgREST requests.
It uses DuckDB 2.0.1 and DuckLake catalog format 1.1.

| Processing threads | Cold p95 | Warm sequential median | Warm concurrent p95 |
| --- | ---: | ---: | ---: |
| Two | 539 ms | 18.2 ms | 35.2 ms |
| Four | 275 ms | 20.3 ms | 37.1 ms |

The workload measures 24 cold backends per configuration and 1000 requests per warm workload. The concurrent workload uses four clients and includes first-use requests.
The four-thread configuration reduces cold latency but increases warm-request cost and CPU use per backend.

Size `dataProxy.plugins[].config.threads` for the CPU and memory available to each reader. Test the intended concurrency before changing this setting.
PgDog has no DuckDB initialization hook. A larger minimum connection count does not initialize DuckDB engines.

### Spill volume

Without a volume, the spill folder uses the container filesystem and node disk. A large spill can fill that disk and cause Kubernetes to evict the pod.

Set `sync.duckdb.tempVolume.enabled` to give the folder a separate volume. Use `type: ephemeral` with fast storage for large spills.
The chart creates a claim for each pod and deletes it with the pod. Use `type: emptyDir` to limit node disk use with `size`.

A disk-backed volume belongs to root. The chart sets the sync pod group through `fsGroup`, which permits the sync user to write to the volume.

Do not use a FUSE bucket mount as the spill folder. Each connection writes and reads small blocks at random.
Bucket mounts perform poorly for that access pattern. Each connection also needs a separate folder.

See [Backups](backups.md) for catalog and object-store recovery. Restore database state and referenced files together.
An image change alone does not reverse catalog format changes.

## Lookup Layout

These settings control the layout of DuckLake files. A query for one value can then read fewer files. A table with no setting works, and the settings help a large table. Use them in the table configuration. The memory values are on the page [DuckDB Memory and Spill](ducklake.md#duckdb-memory-and-spill).

The measurements below describe one test dataset, not a current performance guarantee. Measure the layouts with your data, memory budget and engine version.

### Partition key of an integer range table

An integer range table does not need a partition key for a table of a few gigabytes. The batches of a run are contiguous key ranges, so the minimum and maximum of each file already skip most files. A test with 2.75 million rows (2.4 GB) at a DuckDB memory limit of 2 GB gave these results.

| Layout | Files | Insert time | Peak memory | Files read by a lookup on one value |
| --- | --- | --- | --- | --- |
| No key | 4 | 23 s | 1.2 GB | 1 |
| `bucket` with 8 | 8 | 26 s | 2.3 GB | 1 |
| `bucket` with 16 | 16 | 38 s | 2.5 GB | 1 |
| `SET SORTED BY` the column | none | none | out of memory | none |

A `bucket` key reads every bucket for a range query, because it spreads neighbouring values. Set a `bucket` transform in the table configuration only when the table has hundreds of files and its queries select one value.

Never use the `identity` transform on a column with a different value in each row. DuckLake makes one partition for each value, and the commit runs out of memory.

### Sort columns of an integer range table

A sort on the key gives each file tight row groups, so a lookup on one value reads one row group. DuckLake keeps the rows of one insert in memory, to sort them or to split them into partition files. A sorted or partitioned table therefore gets one insert for each batch file, and an insert has one batch and not the whole table. The same test as above, with the table sorted by the key, gave these results.

| Commit | Files | Time | Peak memory | Row groups read by a lookup |
| --- | --- | --- | --- | --- |
| No sort | 4 | 20 s | 1.2 GB | 3.8 |
| Sorted, one insert for each batch, 2 GB limit | 10 | 12 s | 1.3 GB | 1.0 |
| Sorted, one insert for all batches, 2 GB limit | none | none | out of memory | none |
| Sorted, one insert for all batches, 4 GB limit | 5 | 31 s | 4.2 GB | 1.0 |

A sort in the extraction query alone, with no sort on the table, gave 1.9 row groups for a lookup. Set the sort columns of a table in its configuration. Use the console import with `"ducklake": {"sort": ["cnpj_particao"]}`, or the top-level `sort` list of the Terraform table resource. A change of the sort or of the partitioning makes the next sync rebuild the table.

The commit of a table runs its delete and its inserts in one DuckLake transaction. A failed insert leaves the table as it was.

## Related pages

[Sync](sync.md), [Environment](environment.md)
