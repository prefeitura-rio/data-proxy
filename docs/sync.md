# Sync

This page is the reference for the sync configuration. The sync configuration is a JSON document that declares PostgreSQL schemas, their ingestion sources and source tables. The field `source.type` names the source adapter, and `bigquery` is the only adapter today. Each sync run loads the document once, at its start, so a change never reaches a sync run that already started.

The tables of the `config` schema contain the configuration ([Console](console/configuration.md#configuration-tables)), and the engine reads it with `config.current()`. An empty configuration means there is nothing to sync.

```json
{
  "projects": {
    "sales": {
      "schemas": {
        "orders": {
          "source": { "type": "bigquery" },
          "claim": "preferred_username",
          "tables": [
            {
              "name": "project.dataset.events",
              "strategy": "partitioned",
              "n": 7,
              "ducklake": { "sort": ["event_time", "unit_id"] },
              "rls": [{ "conditions": [{ "column": "unit_id", "unit_type": "unit" }] }]
            }
          ]
        }
      }
    }
  }
}
```

## Schema fields

| Field      | Required                | Meaning                                                                                   |
| ---------- | ----------------------- | ----------------------------------------------------------------------------------------- |
| `source`   | No                      | One external source for every table in this schema. Defaults to `{ "type": "bigquery" }`. |
| `claim`    | When a table uses `rls` | JSON Web Token (JWT) claim matched against `access.policies.subject`.                       |
| `tables`   | No                      | Tables in this PostgreSQL schema. Defaults to `[]`.                                       |
| `ducklake` | No                      | Schema-level DuckLake settings, including `encrypted`.                                    |

The schema key is its short name inside a project. The engine resolves `sales.orders` to the physical schema `sales__orders`. Do not add a schema field to a table entry.

The console export, Terraform and the engine read this same project-grouped document through `config.current()`. Empty projects remain in exports. Imports also accept a top-level `schemas` object, where keys identify physical schemas. A key without a project prefix belongs to `default`.

## Table fields

These fields describe one table of a schema in `sync.json`. The table says which fields are required.

| Field       | Required         | Meaning                                                                                                    |
| ----------- | ---------------- | ---------------------------------------------------------------------------------------------------------- |
| `name`      | Yes              | Reference validated by the schema source. BigQuery uses `project.dataset.table`.                           |
| `strategy`  | Yes              | `full` replaces the DuckLake table, and `partitioned` updates physical partitions.                         |
| `n`         | No               | Keep the newest `n` time partitions.                                                                       |
| `backends`  | No               | Ordered read backends. Default: `[{"backend":"duckdb","source":"ducklake"}]`. Ingestion still uses the schema `source`. |
| `cache_ttl` | No               | Proxy cache lifetime in seconds.                                                                           |
| `rls`       | No               | Rules, each `{"conditions": [...]}`. A table with no rules returns no row, except to a wildcard claim or a `*` grant. See [Security](security/index.md). |
| `ducklake`  | No               | Table-level DuckLake settings, including `sort` and `partitioning`.                                        |
| `ducklake`  | No               | Table-level DuckLake settings, including custom partition transforms.                                      |

## Pipeline

The scheduled `run_sync` workflow plans the changed tables and partitions, dumps them as scratch Parquet files and publishes each schema to its DuckLake catalog. Publishing runs in parallel across schemas and in sequence within a schema, so each catalog has one writer. After a publication, the workflow expires old snapshots, merges and rewrites files and cleans orphaned files. A maintenance error does not stop the sync run. An internal DBOS schedule also queues DuckLake maintenance every 30 minutes, including idle catalogs. [Sync layer](architecture/sync.md) lists the workflows and shows the sequence.

## DuckLake partitioning and encryption

DuckLake partitioning follows the source partition column by default only for a time partitioned source. An integer range source gives the table no partitioning. The column can have a different value in every row, and DuckLake makes one partition for each value. A table can set its own partitioning with transforms such as:

```json
"ducklake": {
  "partitioning": [
    { "column": "event_time", "transform": "month" },
    { "column": "unit_id", "transform": "bucket", "buckets": 16 }
  ]
}
```

An integer range table of a few gigabytes needs no partition key, because the batches of a run are contiguous key ranges. Set a `bucket` transform only for a table with hundreds of files. Never use `identity` on a column with a different value in each row. See [the measured layouts](operations/lookups.md#partition-key-of-an-integer-range-table).

Changing a table transform triggers a full table rewrite before the writer publishes the new layout. Configure encryption only under the schema-level `ducklake.encrypted` setting. The engine rejects table-level encryption, because DuckLake encryption is catalog scoped.

## Schema evolution

Before publication, the writer compares the incoming Parquet schema with the existing DuckLake table. The source schema is authoritative. The writer adds new columns, drops removed columns and sends type changes directly to DuckDB. DuckDB rejects a change when its cast is invalid.

A rename appears as removal of the old column and addition of a new column. The writer does not enforce a lossless-promotion policy. Review source schema changes before a sync, especially removals and type changes. Inserts use column names rather than column positions.

## Catalog lifecycle

The sync workers write the catalog as `ops` through the primary, and every PostgreSQL pod reads it as `duckdb` from its own instance. The Parquet files are at `s3://<bucket>/ducklake/<schema>/<table>/`. See [Serving layer](architecture/serving.md#ducklake-read-path).

## Read backends

The table's `backends` list controls reads independently of ingestion. The configuration rejects `fallback`.
Entries on the same backend share one request. Each entry receives disjoint include and exclude selections.

```json
{
  "name": "project.dataset.events",
  "strategy": "partitioned",
  "backends": [
    {"backend": "duckdb", "source": "ducklake"},
    {"backend": "crm", "reference": "events"}
  ]
}
```

The owner must register custom backends before a request uses them. A disabled or unavailable selected backend fails the whole request.
A pinned snapshot selects DuckLake only. It never invokes another backend.
The current DuckDB composer accepts DuckLake only. Other DuckDB sources fail until their composer support arrives.
See the [backend guide](backends.md).

## Adding a source

A source is responsible for synchronization ingestion. It validates references, creates DuckDB scan expressions, reports modification and partition state, caches external clients and declares DuckDB extensions.

Register the source in `sync/src/sync/sources/registry.py`.

Each PostgreSQL schema has exactly one source. Add `source.settings` only when a source requires non-secret settings. Put credentials in environment variables or Kubernetes Secrets, not in `sync.json`.

The schema source controls ingestion only. It does not automatically become a read backend.

## Partitions

A `full` table creates one dump task. A partitioned table creates one extraction task for each batch of contiguous changed partitions. Each batch writes one Parquet file. See [Dump batches](operations/keda.md#dump-batches).

| Source type       | `n`       | `__NULL__`                        |
| ----------------- | --------- | --------------------------------- |
| Time partitioned  | Supported | Ignored                           |
| Range partitioned | Rejected  | Synced as the remainder partition |

`__UNPARTITIONED__` is unsupported and stops planning.

## Schema initialization

The provision job creates the role that reads the metadata of each configured schema, and then the schema. Goose creates `access.policies`, `access.audit`, their row policies and their triggers. The job doesn't create application data tables in PostgreSQL. The sync workflow creates the views.

Application table names are PostgreSQL views over DuckLake functions.

---


## Snapshot retention

DuckLake maintenance enforces both a count cap and an age cap for each schema catalog. Defaults are `DUCKLAKE_MAX_SNAPSHOTS=5` and `DUCKLAKE_SNAPSHOT_EXPIRATION=7d`.

Maintenance expires a snapshot when it exceeds either limit, except the current snapshot. Compaction and rewriting run first, so their commits count toward the cap too. Five snapshots means five DuckLake commits, not five sync runs. A busy sync can consume that history window.

Maintenance runs after publication and at minutes 0 and 30 through the internal `ducklake-maintenance` DBOS schedule. Scheduled maintenance shares each schema's publish queue partition, so it cannot overlap publication for that schema. It skips removed schemas and uninitialized catalogs. User-managed sync schedules and the separate PostgreSQL cleanup CronJob remain unchanged.

The cap applies after successful maintenance, not after every individual commit. Existing catalogs can exceed it before maintenance runs. Expiration uses the actual retained snapshot list, not differences between snapshot IDs. Physical-file cleanup keeps its existing age policy, so metadata expiration does not guarantee immediate disk savings.

Use `ducklake.maxSnapshots` in Helm to override the count cap with a positive integer. Keep a larger value when change-feed consumers need a longer window. A count cap can shorten time travel below seven days. Expired snapshots and cursors return 404. Rebuild consumer state from current data before obtaining a new cursor.
