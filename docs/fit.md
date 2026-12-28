# When Data Proxy fits

Data Proxy serves synced copies of source tables through a REST API with per-caller row access. BigQuery is the only ingestion source adapter.

## Use cases

### Dashboards and applications that read source data

Use Data Proxy when callers need an API over selected source tables and can accept synchronization delays. The database applies row policies to each caller.

See [Using the API](using.md) and [Row authorization](internals/serving.md#schema-and-row-authorization).

### Consumers of changes to synced data

Use the change feed when consumers can process DuckLake changes within snapshot retention. Consumers must rebuild their state if their cursor expires.

See [DuckLake change feed](using.md#ducklake-change-feed).

### Notebooks over authorized schema files

The console gives users with `read_files` permission signed links to the files of an authorized schema. The notebook reads those files directly from object storage.

See [Query tab](console.md#query-and-notebooks) for file access and its scope.

## When another approach fits better

### Writes to source tables

The data table endpoints are read-only. Use the source system to insert, update or delete source rows.

Configuration changes and sync controls use separate management APIs. See [RPC reference](rpc.md).

### Immediate visibility of changes

A source write does not immediately reach API readers. Synchronization, publication, replication and caching affect when readers see new data.

Use a transactional database when a read must immediately reflect a preceding write. See [Sync architecture](architecture.md#sync-layer) and [Topology](internals/topology.md).

### Ingestion from another source

A custom read backend does not add an ingestion source. A source other than BigQuery needs its own adapter.

See [Adding a source](internals/sync.md#adding-a-source) and [Read backends](internals/sync.md#read-backends).

## Selection checklist

1. Does an implemented adapter support your source tables, or can you implement one?
2. Can applications read a copy instead of writing through the data API?
3. Can callers accept the delay between source changes and API responses?
4. Can you define token scopes and row policies for the callers?
5. Can you operate PostgreSQL, object storage and the sync workers?
6. If you use the change feed, can consumers recover after history expires?

Read [Behaviors to expect](behaviors.md) before integrating a client.
