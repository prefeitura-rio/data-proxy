# DuckDB Memory and Spill

These values tune the memory and the spill of the sync workers. The defaults are in [`chart/values.yaml`](https://github.com/prefeitura-rio/data-proxy/blob/main/chart/values.yaml). [KEDA Scaling](keda.md) describes the scale of the workers.

| Value | Default | Effect |
| --- | --- | --- |
| `sync.duckdb.memoryLimit` | `1GB` | The memory of each DuckDB connection of a sync worker. DuckDB spills to the disk beyond it. |
| `sync.duckdb.threads` | `2` | The threads of each DuckDB connection. |
| `sync.duckdb.tempDirectory` | `/tmp/duckdb` | The folder where DuckDB spills beyond `memoryLimit`. Each connection makes a folder of its own in it. |
| `sync.duckdb.tempVolume.enabled` | `false` | Mounts a volume at `tempDirectory`. When it's off, the spill uses the filesystem of the container, which is the disk of the node. |
| `sync.duckdb.tempVolume.type` | `ephemeral` | `ephemeral` makes a claim for each pod and deletes it with the pod. `emptyDir` uses the disk of the node. |
| `sync.duckdb.tempVolume.size` | `50Gi` | The size of the claim, or the size limit of the `emptyDir`. |
| `sync.duckdb.tempVolume.storageClassName` | empty | The StorageClass of the claim. Empty uses the default StorageClass. |

## Memory

Without explicit limits, DuckDB can use 80% of available memory and every available thread. Concurrent task connections compete for that memory. Set per-connection limits and leave process headroom to reduce `OOMKilled` failures.

`sync.duckdb.memoryLimit` limits each connection. Each connection has its own spill folder, because two connections in one folder overwrite the files of each other and DuckDB crashes. Dump concurrency limits only the dump queue. Publication and scheduled maintenance serialize within each schema partition, not across the worker. Several schema partitions can use connections on one worker at the same time.

Budget memory for every expected concurrent DuckDB connection, plus Python, extension and query overhead. Keep that budget below `sync.resources.limits.memory` with headroom. `memoryLimit` is not a limit for the whole process. Do not assume that dump concurrency plus two bounds the connection count. Measure peak memory with the intended number of active schemas.

A row group is in memory while DuckDB writes it. The default of 122880 rows needs more than 3 GB for a table with wide JSON columns. The dump writes row groups of 10000 rows. The publish writes row groups of 122880 rows and stops a row group at 32 MB. The limit in bytes, not the rows, bounds the memory of wide tables. The two widest tables took 1.1 GB with it, and they ran out of memory at 1 GB without it. A narrow table keeps the large row groups, which DuckDB reads about twice as fast as groups of 10000 rows.

## pg_data_proxy installation

The PostgreSQL image must contain `pg_data_proxy` before console migration 38 runs. This migration installs the FDW. The DuckDB plugin comes as a second image, the entry `pg_data_proxy_duckdb` of the chart value `plugins`, which CloudNativePG mounts into every instance. Add another backend plugin as another entry of that list.
Serving reconciliation replaces API views afterward. Migration 39 updates maintenance and console metadata. Migration 40 adds object comments. No migration changes the DuckLake catalog format.

1. Build and approve the PostgreSQL image and the DuckDB plugin image through the existing release flow.
2. Update every CNPG instance, including standbys. Wait for the rollout and readiness checks to complete before starting migrations.
3. Verify control version 1.0.0 and load the library on the primary and each reader with the administrative role:

   ```sql
   SELECT name, default_version
   FROM pg_available_extensions WHERE name = 'pg_data_proxy';
   LOAD '$libdir/pg_data_proxy';
   ```

4. Run the normal sync migration job. It applies `00038_pg_data_proxy.sql` after version 37.
5. Verify extension version, private schema and owner. Then permit reconciliation to create dependent serving objects.

An old image fails the availability check with SQLSTATE `58P01`. An incompatible existing extension fails instead of receiving an ownership change. Correct the image or installation before repeating the migration job.

Rollback must first restore usable serving definitions and remove dependent foreign tables and servers. Migration Down uses `DROP EXTENSION` without CASCADE and refuses to destroy those dependencies.

An image-only rollback cannot remove extension catalogs or repair foreign tables.
The native rehearsal verifies SQL restoration, streaming standby reads and restart ordering. CNPG, Parquet and actual old-image verification remain release gates.

## DuckDB 2 migration

The sync worker uses DuckDB 2.0.1. PostgreSQL uses pg_duckdb 1.2.2, which embeds the same engine version. The Nix build of the PostgreSQL image locks the `pg_duckdb` release in `devenv.yaml`.

DuckDB keeps its native asynchronous I/O defaults. The `threads` setting limits query-processing threads, not asynchronous I/O threads. Automatic read-ahead shares the engine memory budget. Measure peak memory, thread counts and latency with concurrent sync tasks and PostgreSQL backends before production promotion.

The datasketches extension comes from Query.Farm's signed repository. The image carries the extension and the repository file with its public signing keys. The PostgreSQL init container copies those keys into the instance home before DuckDB starts. Serving requests load the installed extension without fetching repository keys or disabling signature checks. Each backend explicitly loads `httpfs`, `postgres_scanner` and `ducklake` before attaching a catalog.

### Reader latency

Each PostgreSQL backend owns a DuckDB engine. Its first data query loads extensions and verifies their signatures. Opening a pooled PostgreSQL connection does not initialize DuckDB. Pool growth, recycling and failover can therefore place this work on a request.

DuckDB 2 hashes extension segments through its task scheduler. Older versions create separate hashing threads. The larger 2.0.1 extension files also increase the verification work. Keeping long-lived backends reduces the frequency, but not the cost, of first-use requests. Do not disable signature verification to remove that cost.

A controlled test uses eight CPU cores, one million identical Parquet rows, an S3 endpoint and authenticated PostgREST requests. It compares the same queries and data through PostgreSQL-backed catalogs:

| Reader and processing threads | Cold p95 | Warm sequential median | Warm concurrent p95 |
| --- | ---: | ---: | ---: |
| DuckDB 1.5.4, two threads, catalog 1.0 | 172 ms | 13.8 ms | 25.0 ms |
| DuckDB 2.0.1, two threads, catalog 1.0 | 540 ms | 18.1 ms | 35.9 ms |
| DuckDB 2.0.1, two threads, catalog 1.1 | 539 ms | 18.2 ms | 35.2 ms |
| DuckDB 2.0.1, four threads, catalog 1.1 | 275 ms | 20.3 ms | 37.1 ms |

The test records 24 cold backends per configuration and 1000 requests per warm workload. The concurrent workload uses four clients and includes new-backend requests. Every request above 100 ms corresponds to the first data query on its backend. Catalog migration does not explain the measured spike.

On an eight-core reader, the existing `cnpg.duckdb.threads: 4` setting reduces cold latency in this workload. This changes processing threads, not `async_threads` or automatic read-ahead. It also increases warm-request cost and changes the CPU budget per active backend. Keep the default until measurements establish enough CPU and memory headroom for the intended concurrency.

Four threads do not eliminate simultaneous first-use spikes: three new backends reach 458 ms in this test. A two-core reader also misses the 300 ms cold threshold with four threads. Do not apply this setting without a capacity test. Removing the remaining first-use cost needs faster verified extension loading or pool initialization before traffic admission. The current PgDog configuration has no DuckDB initialization hook. Raising the minimum connection count alone does not initialize its engines.

### Coordinated engine and catalog upgrade

The DuckDB 2.0.1/DuckLake 1.1 upgrade creates new catalogs and migrates an existing catalog when a writer attaches it.
The separate `pg_data_proxy` cutover does not perform that catalog upgrade. An older engine cannot read a migrated catalog. Do not perform an unattended rolling upgrade with old readers or writers still active.

1. Schedule a maintenance window. Pause API and console traffic. Stop new sync work and drain existing requests, publication, maintenance and provisioning jobs.
2. Set `sync.replicas: 0` through Helm. This stops workers and recovery and pauses KEDA. Confirm that no old worker remains.
3. Create a fresh CNPG backup and preserve its referenced object-store files. Verify restore before production migration. Do not expire snapshots or delete objects during recovery preparation.
4. Upgrade every CNPG instance to the new PostgreSQL image while workers remain stopped. Wait for every instance to become healthy. Check DuckDB 2.0.1 on the primary and each reader with `SELECT * FROM duckdb.query('SELECT version() AS engine_version')`.
5. Deploy the new sync image with zero replicas. Run the attachment sweep below in a one-off Job with that image and the sync Deployment's environment, service account, volumes and resource limits. Use `restartPolicy: Never` and `backoffLimit: 0`. Never start the normal worker command in that Job.
6. Require a verified 1.1 result for every existing configured catalog, including idle schemas. Reconcile serving definitions for all configured schemas, even without source changes. The sweep below performs both operations. Resolve unmanaged catalogs before migration. Do not delete a catalog solely to pass the inventory check.
7. Restart every PostgreSQL serving backend before resuming traffic. Cached DuckLake attachments reject a catalog that another connection migrated. A PostgreSQL cluster restart clears attachments on all instances. Closing only PostgREST client connections does not clear a transaction pool's server backends.
8. Verify scoped catalog-reader grants, console query grants, snapshot reads, row policies, counts, aggregates, HLL estimates, partition changes and notebook reads.
9. Restore the intended worker replicas. The new workers promote their own DBOS application version when they start. Verify with the command below that it's the latest. Check that queued work starts before you resume traffic and schedules.

Keep data inlining and deletion vectors disabled. Notebooks retain DuckDB-WASM 1.32.0. The build uses the Parquet extension of the engine version that `duckdbVersion` in `console/package.nix` names, with a pinned hash. Verify ordinary Parquet reads and deleted rows after migration. The format upgrade does not convert existing JSON columns to VARIANT or enable notebook VARIANT support.

### Migrate existing catalogs without publishing

Run this Python script only after the maintenance and backup steps. It uses the installed writer attachment, including its migration options. It inventories every existing catalog in the configured catalog database and refuses unknown schemas before changing any catalog. It includes configured catalogs with no source changes or tables. Uninitialized schemas need no migration: their first publication creates a 1.1 catalog.

The script attaches each existing catalog once and checks its version. It then reconciles serving definitions across all configured schemas and notifies PostgREST. Shared serving functions belong to the DuckDB extension. It does not publish data, compact files, expire snapshots or remove objects. A failed sweep can leave some catalogs migrated. Keep maintenance active, correct the failure and repeat the sweep. Repeated attachments preserve the catalog's rows and snapshots.

```python
import asyncio

from sync.duckdb import DuckDB
from sync.ducklake import DuckLakePaths, attach_catalog
from sync.models import SyncConfig
from sync.postgres import Postgres
from sync.schema import notify_postgrest
from sync.settings import settings
from sync.state import read_sync_config
from sync.views.reconcile import reconcile_views


async def migrate():
    async with Postgres.connect(
        settings.DBOS_SYSTEM_DATABASE_URL.get_secret_value()
    ) as connection:
        config = SyncConfig.model_validate_json(await read_sync_config(connection))

    async with Postgres.connect(
        settings.DUCKLAKE_CATALOG_URL.get_secret_value()
    ) as connection:
        rows = await connection.query(
            "SELECT n.nspname FROM pg_namespace n JOIN pg_class c "
            "ON c.relnamespace = n.oid WHERE c.relname = 'ducklake_metadata' "
            "AND c.relkind = 'r'"
        )
    catalogs = {row[0] for row in rows}
    unknown = catalogs - config.schemas.keys()
    if unknown:
        raise RuntimeError(f"Inventory unmanaged catalogs first: {sorted(unknown)}")

    for name in sorted(catalogs):
        async with DuckDB.connect() as connection:
            await attach_catalog(
                connection, DuckLakePaths.for_schema(name),
                config.schemas[name].ducklake.encrypted,
            )
            version = await connection.query(
                "SELECT value FROM __ducklake_metadata_dl.ducklake_metadata "
                "WHERE key = 'version'"
            )
            if version != [("1.1",)]:
                raise RuntimeError(f"Unexpected catalog version for {name}: {version}")
        print(f"{name}: DuckLake 1.1 verified", flush=True)

    async with Postgres.connect(
        settings.PG_DATABASE_URL.get_secret_value()
    ) as connection:
        if await reconcile_views(connection, config):
            await notify_postgrest(connection)
    print("Serving definitions reconciled for every configured schema", flush=True)


asyncio.run(migrate())
```

The catalog reader needs SELECT on all migrated metadata tables and no access to another schema's metadata. The provisioning job grants these rights and sets default privileges for the catalog writer. Verify them with the scoped reader role, not a superuser.

### Select the registered worker version

A worker marks its own DBOS version as the latest when it starts, also after a rollback. Run this command with the sync image and environment of the workers. It checks the result, and it promotes the version when the workers didn't start:

```python
from dbos import DBOSClient
from sync.settings import settings

client = DBOSClient(
    system_database_url=settings.DBOS_SYSTEM_DATABASE_URL.get_secret_value(),
    dbos_system_schema=settings.DBOS_SYSTEM_SCHEMA,
)
try:
    client.set_latest_application_version(
        settings.DBOS_APPLICATION_VERSION,
        application_name=settings.DBOS_APPLICATION_NAME,
    )
    assert client.get_latest_application_version()["version_name"] == settings.DBOS_APPLICATION_VERSION
finally:
    client.destroy()
```

### Recovery

Before any catalog migration, an engine rollback can restore the previous images. After migration, restoring only the images cannot work. Restore the catalog database to the backup or recovery point before migration and restore access to every referenced object-store file. Restore catalogs and object-store state together. Keep writers, maintenance and traffic stopped until readers verify that state.

Use `DBOSClient.set_latest_application_version` to restore the previous worker default before restarting old workers. Preserve applied Goose migration files and checksums, including unrelated authorization migrations. Rehearse catalog restore locally. A logical catalog restore does not verify CNPG physical backup recovery: production still requires that separate check.

## Spill volume

Without a volume, the spill folder is on the filesystem of the container, which is the disk of the node. A large spill can fill that disk, and then Kubernetes evicts the pod.

Set `sync.duckdb.tempVolume.enabled` to give the folder a disk of its own. Use `type: ephemeral` with a fast `storageClassName` for a large spill: the chart makes a claim for each pod and deletes it with the pod. Use `type: emptyDir` to cap the use of the node disk with `size`.

A disk-backed volume belongs to root. The chart sets `fsGroup` on the sync pod to the group of the sync user, so the sync can write to the volume.

Don't mount a bucket through FUSE as the spill folder. Each connection writes and reads small blocks at random, and a bucket mount is slow for that access. Each connection also needs a folder of its own.
