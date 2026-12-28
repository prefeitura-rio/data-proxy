# `pg_data_proxy` development

**Read this when** you change the foreign data wrapper, the planner or the backend dispatch. The [Modules](#modules) table lists the file for each job.

The core serves read-only foreign tables through owner-controlled backends. It contains no DuckDB execution code.
The separate `pg_data_proxy_duckdb` extension consumes the public library ABI.

## Read path

A foreign table requires the `backends` option. It lists entries in source priority order.
Use `duckdb:ducklake` for a DuckLake source.
The column option `source_type` records the source type. PostgreSQL types define the result contract.

```sql
CREATE FOREIGN TABLE project.orders (
    id bigint OPTIONS (source_type 'BIGINT'),
    name text OPTIONS (source_type 'VARCHAR')
) SERVER data_proxy OPTIONS (backends 'duckdb:ducklake,crm');
```

Sync calls `data_proxy.publish(schema, table, definition)` to create the foreign table, metadata, signature and request-role grant atomically.
The publisher rejects native tables and foreign tables of another FDW. A failed publication preserves the previous table.
`SchemaConfig.connection` selects ingestion only. Each table's `backends` list controls reads.


```mermaid
{{#include ../diagrams/scan-read-path.mmd}}
```

1. PostgreSQL plans the scan without reading claims, policies or source rows.
2. The first scan iteration resolves `data_proxy.access(regclass)` as the extension owner.
3. Access checks token permissions and schema access, then returns policy and disjoint source selections.
4. The core groups sources by backend and creates one protocol 1 request for each backend.
5. The core checks each selected registry entry before any backend starts.
6. Each backend fills the scan tuplestore. The scan returns rows only after every selected backend succeeds.

Backend entries with `coverage: "synced"` use published synced coverage. Other entries receive the remaining selection.
Table reads use current rows.

Historical table reads have no request interface.
A disabled or unavailable selected backend fails the whole scan. The core restores caller privileges after success or an error.

A NULL policy causes no backend call. Prepared statements and rescans resolve access again with the current claims.
Owner execution restricts `search_path` to `pg_catalog, pg_temp`.

It restores caller privileges and GUC state after success or an error.

The planner intersects the configured backends' capabilities before it selects exact work.
It sends supported predicate trees and retains every base-row qualification as a PostgreSQL recheck.
Source types prove exact representations, including decimals with at most 18 digits.
Unknown representations, collations and expressions remain local.

PostgreSQL always sorts and applies the final limit. The plugin never claims pathkeys.
A top-N request requires a complete supported order, a declared `unique_key` and exact input qualifications.
Sync takes the declaration from `config.tables.unique_key` and publishes it as a foreign-table option.
The declared column must be unique and never NULL. The owner asserts this property.

The backend fetch count includes the offset. A local qualification, join, window or distinct operation forbids an unsafe cut.
Sources on different backends append their disjoint top-N candidates before the PostgreSQL sort.

No k-way merge or backend-order validation is necessary because PostgreSQL owns the sort.

Aggregates push only to one backend, with complete exact input qualifications and supported bare grouping keys.
Different backends, aggregate modifiers and unsupported expressions retain PostgreSQL aggregation.
The DuckDB composer unions same-backend sources before aggregation or top-N operations.

It resolves source loaders and scan functions through `backends.duckdb__sources` by connection name.
The extension seeds only `ducklake`. Provisioning supplies named connections, including those with the BigQuery adapter.
A missing source definition fails instead of returning partial data. See [Named source connections](backends.md#named-source-connections).

## Executor contract

Protocol 1 requests carry `version`, `request_id`, `operation`, `table`, `columns`, `sources`, `policy` and `options`.
Optional `predicates`, `order`, `limit` and `aggregate` fields describe exact work. Numeric values travel as strings.

The table reference and `table.settings` come from owner-published metadata.
The DuckDB C scan reads only the request and its own source registry, never core metadata or access functions. Each source contains its name, reference, include selections and exclude selections.

The policy remains structured JSON data, never caller-supplied SQL.
The core replaces request options with the current registry options.

The DuckDB library backend composes SQL in C and attaches the owner-published DuckLake catalog.
It quotes identifiers and values separately. Include, exclude and policy conditions apply inside every source scan, before the union.

DuckDB returns text through an SPI cursor. PostgreSQL input functions enforce foreign-column types and type modifiers.
A separate conversion memory context bounds temporary allocations per row.

The tuplestore can spill under `work_mem`.

DuckDB returns AVG as exact sum/count text carriers. The C adapter divides them with PostgreSQL numeric functions.
An SQL division beside `duckdb.query` is unsafe because pg_duckdb can translate its numeric casts to fixed decimals.
A denied ungrouped aggregate produces count zero and NULL for the other measures without a backend call.

A SQL handler takes `jsonb` and returns `SETOF record`. The core declares its expected columns from the foreign table.
A library handler receives the expected descriptor and core-owned tuplestore through the public C API.

It appends rows directly. The core counts the tuplestore delta without another store or copy.
Both handler types must enforce policy and selections.

They must fail instead of returning a partial result after an error.

See the [backend guide](backends.md) for registration, capabilities and the public library API.

## Shared RPCs and diagnostics

`api.approx_count_distinct` applies the same execution-time access path as foreign scans.
Every selected backend must declare the approximate-count capability. Missing support raises `PT409`.
The DuckDB extension uses `datasketches` with precision 4 to 21.
`api.current_snapshot` and `api.changes` use checked schema context and extension-owned functions.
Sync does not render snapshot or changes wrappers.

Ordinary EXPLAIN reads catalog facts only. EXPLAIN ANALYZE adds the backend names and returned row counts.
The superuser-only `pg_data_proxy.explain_requests` setting adds request text.
The output also checks current superuser privileges, so a later role change cannot expose requests.

Backend calls retain PostgreSQL `statement_timeout` and cancellation. The core adds no separate backend-timeout setting.
Backend authors must propagate cancellation and set timeouts on external calls.

## Modules

| File | Responsibility |
| --- | --- |
| `plugin/src/pg_data_proxy.h` | The core internal header. |
| `plugin/extensions/duckdb/src/pg_data_proxy_duckdb.h` | The DuckDB library internal header. |
| `plugin/include/pg_data_proxy_backend.h` | The public library-backend ABI. |
| `plugin/src/fdw.c` | Planner callbacks, EXPLAIN and public estimates. |
| `plugin/src/plan.c` | Capabilities, exact predicates, bound values and safe top-N requests. |
| `plugin/src/upper.c` | Single-backend grouping and aggregate paths. |
| `plugin/src/core.c` | Versioned public typing, binding and authorized dispatch services. |
| `plugin/extensions/duckdb/src/api.c` | Typed RPC filter parsing and approximate distinct counts. |
| `plugin/src/options.c` | Foreign-table and column options. |
| `plugin/src/scan.c` | Query-owned tuples, iteration and rescan state. |
| `plugin/src/backend.c` | Owner execution, request grouping, registry checks and generic dispatch. |
| `plugin/extensions/duckdb/src/duckdb.c` | Public ABI callback, loaders, attachment, SPI and typed rows. |
| `plugin/extensions/duckdb/src/compose.c` | Source scans, predicates, unions, aggregates and top-N SQL. |
| `plugin/extensions/duckdb/src/policy.c` | The closed policy grammar and typed rendering. |
| `plugin/extensions/duckdb/src/interval.c` | Interval validation and DuckDB predicates. |

## Planned and estimated counts

The `rows` option supplies the public estimate. The default is 1000. Planning never reads authorized source rows.
The same SQL uses the same public estimate across subjects. Ordinary `EXPLAIN` invokes no backend.

The count modes are in [Counts](pushdown.md#counts).


## Related pages

[Serving](serving.md), [Pushdown](pushdown.md), [Backend registry](backends.md), [Plugin build and release](plugin-build.md)
