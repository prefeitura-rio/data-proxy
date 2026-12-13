# Serving layer

The serving layer answers API reads. It checks the token, uses the cache and reads only the rows that the access policy allows.

## Parts

| Part | Work |
| --- | --- |
| Istio gateway | Checks the JSON Web Token (JWT) signature, issuer and audience. |
| Proxy | Checks the cache, forwards the request unchanged, and retries a failed read. See [Proxy](../proxy/index.md). |
| Redis | Stores the cached answers. Redis is a cache and never a source of truth. |
| PostgREST | Switches to the database role of the token, runs `postgrest.pre_request`, and reads one foreign table for each source table. |
| PgDog | Pools the connections and routes each transaction. See [What PgDog does](#what-pgdog-does). |
| PostgreSQL primary/standby | Executes SQL, local rechecks, joins and pagination. |
| `pg_data_proxy` | Selects compatible foreign paths, validates the trusted callback boundary and reads through SPI. |
| Private SQL readers | Authorize rows and select source coverage and snapshots under `SECURITY DEFINER`. |
| `pg_duckdb` | Runs DuckDB inside PostgreSQL. It reads the DuckLake catalog and the Parquet files. |

## Request sequence

The diagram shows one API read, from the JWT check at the gateway to the cached answer. It covers the cache, the role switch, the row-level security checks, the DuckLake scan and the fallback to the source.

```mermaid
{{#include ../diagrams/api-read-sequence.mmd}}
```

Each foreign table calls a private reader that checks the access policy. The reader plans DuckLake and optional partition fallback coverage from `data_proxy.state`. It applies row policy before source reads. PostgreSQL merges both row streams for fallback tables and retains predicate rechecks.

Unsupported expressions retain the PostgreSQL path. See [Query pushdown](../proxy/pushdown.md).

The planner can execute compatible single-source aggregates in DuckDB. Fallback tables retain local ordering and aggregation. See [Query pushdown](../proxy/pushdown.md#aggregates).

## Planning and operations

The FDW sends typed predicate and aggregate requests, not PostgREST grammar or client SQL.
Private SQL readers own row authorization. The planner never derives estimates from the caller's authorized cardinality.
Ordinary EXPLAIN shows a foreign scan with `pg_data_proxy execution: private SPI executor`.
Compatible aggregate paths report complete DuckDB groups. PostgreSQL handles unsupported shapes and global fallback aggregation.

The cutover does not change the DuckLake catalog format.
See the [operator runbook](../operations/plugin-rollout.md) before migrations, reader restarts or rollback.
Restoring an old image without restoring its SQL relations cannot restore the old API contract.

## What PgDog does

PgDog is a connection pooler between PostgREST and PostgreSQL. It runs `pgdog.replicas` pods (two by default) and has no scaler.

| Traffic | Goes to | Why |
| --- | --- | --- |
| A read-only transaction (each `GET`) | A standby, through the `-ro` Service | Reads spread over the standbys. |
| Any other transaction (a write or a function call) | The primary, through the `-rw` Service | Only the primary accepts writes. |
| The `LISTEN` connection of PostgREST | The primary | PgDog never gives a read/write session, so PostgREST connects to the `-rw` Service itself. |
| A read while no standby can serve | The primary | The read still succeeds. |

PgDog pools transactions, so many PostgREST connections share a few PostgreSQL backends. The pool uses the `serving` login. PgDog reads the log position of each standby and sends no read to a standby that's more than 16 MiB behind. CNPG removes the same standby from the `-ro` Service. See [Topology](../operations/topology.md) for the failure behavior.

## DuckLake read path

Each PostgreSQL schema has one DuckLake catalog. The catalog is a metadata schema with the same name, in the `ducklake` database of the CNPG cluster. Two roles use the database:

| Role | Used by | Access |
| --- | --- | --- |
| `ops` | The sync workers, through the `-rw` Service. | Owns the database and creates the metadata schemas. |
| `duckdb` | `pg_duckdb` in every PostgreSQL instance. | Reads every metadata schema. Can't write. |

A catalog reaches the readers in this order:

1. The writer (a sync worker) commits a snapshot to the primary.
2. CNPG streaming replication copies the catalog to every standby.
3. A `pg_duckdb` backend attaches the catalog of its own instance through `localhost`.

A backend that attached earlier sees a new snapshot at the start of its next query. Nothing refreshes the readers, and nothing restarts PgDog.

The DuckDB secrets `ducklake_catalog_pg` (the PostgreSQL login of the catalog) and `ducklake_catalog` (the catalog itself) contain the address and the credentials. The `configure-db` Job writes them as persistent secrets to the shared volume. The same Job sets default privileges, so `duckdb` can read every metadata schema that `ops` creates later.

The writer writes the Parquet files before it commits the snapshot, so a catalog never points at a missing file. A standby can be a few seconds behind the primary. Snapshot expiration keeps the files that an older snapshot uses. See [Sync layer](sync.md#ducklake-write-path).
