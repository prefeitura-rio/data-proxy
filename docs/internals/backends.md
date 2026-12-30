# Backend registry

**Read this when** you add a backend, register a handler or debug a request that a backend rejects.

The core provides the FDW, planner and backend dispatch. It contains no engine names, source type spellings, engine settings or engine-specific RPCs.
DuckDB is the library extension `pg_data_proxy_duckdb` under `plugin/extensions/duckdb/`.

```mermaid
{{#include ../diagrams/backend-dispatch.mmd}}
```

**Where to look in the code:** `plugin/src/registry.c` (registry checks) and `plugin/src/stream.c` (dispatch), `plugin/include/pg_data_proxy_backend.h` (public ABI) and `plugin/extensions/duckdb/src/duckdb.c` (the DuckDB handler).

All SQL and library backends use the private `backends` schema.
Extension-owned helper objects use `backends.<extension>__<object>`, such as `backends.duckdb__sources`.
PostgreSQL reserves the `pg_` schema prefix.

Backend extensions create no separate schema under this convention.
Backend registry names cannot contain `__`. This reserves the separator for extension-owned helpers.

PostgREST does not serve this schema. Request roles cannot register handlers or modify the registry.

## Register a handler

The extension owner creates a handler in `backends`. SQL handlers take `jsonb` and return `SETOF record`.
C handlers take `internal` and return the backend routine as `internal`.
It must declare `STABLE`, and its owner must match the owner of `pg_data_proxy`.

```sql
SELECT backends.register(
    'crm',
    'backends.crm(jsonb)'::regprocedure,
    '{"predicates":{"bigint":["eq","lt"]},"limit":true}'::jsonb
);
```

`data_proxy.backends` stores the name, handler identity, capabilities and enabled flag.
Registration updates an existing backend but does not enable a disabled backend.

`CREATE EXTENSION pg_data_proxy_duckdb` creates `backends.duckdb(internal)` and registers it through the same API as other library backends.
Its control file requires `pg_data_proxy` and `pg_duckdb`.
`backends.duckdb__sources` describes sources inside that backend. Only `ducklake` has a seeded entry.
Only the owner supplies source load statements and scan-function names. A source is not a separate backend.

## Named source connections

Provisioning calls `backends.duckdb__provision_connections(document)` as the extension owner with the complete deployment connection map.
The function reconciles named connections and preserves `ducklake`. It rejects unsupported adapter types and settings.
Only BigQuery works as a source adapter, and its settings must remain empty.

Read entries use the connection name in `source`, such as `{"backend":"duckdb","source":"test"}`.
Source names preserve case, dots and hyphens. Read entries reject commas, colons, double quotes, whitespace and control characters.

The schema's `connection` independently selects ingestion. Both resolve the named deployment definition, not an implicit adapter name.
The registry stores connection names, adapter types, loader statements and scan-function names. It stores no credential content.

A nonempty `credentials.existingSecret` selects `/sources/<name>/key.json`. Without it, the adapter uses workload identity.
Separate names can use the same adapter with separate identities. BigQuery attachments use connection-specific credentials and read-only access.
The backend retains the original `project.dataset.table` reference and rejects unknown connection names.
See [Named connections](../k8s.md#named-connections) for deployment configuration.

## SQL handler calls

The core calls a registered SQL handler with one bound `jsonb` request and a column declaration from the trusted query plan.
PostgreSQL checks returned record types against that declaration. An incompatible row fails the request.

Each scan validates all selected registry entries before opening a handler. Disabled backends fail before execution.
Registry state and capabilities follow the scan snapshot. A registry change affects new scans, not a cursor already in progress.
The core still checks the handler function contract at dispatch.

A NULL policy produces no handler call.

Execution uses the extension owner's database privileges and `search_path = pg_catalog, pg_temp`.
Qualify handler source names or set an explicitly trusted search path.
The core preserves claim settings and restores caller privileges and GUC state after success or an error.
A handler must enforce policy, include and exclude selections, exact predicates, ordering, limits and aggregates that its capabilities accept.
A handler must raise an error instead of returning a partial result after failure.
The core preserves the handler's SQLSTATE.

The core fetches SQL handlers through invisible SPI cursors in batches of at most 1024 rows. It avoids a complete SPI result table.
PostgreSQL or the SQL handler implementation can still materialize intermediate results. SQL function wrappers can materialize their results.

## Library handlers

Compile a library against the same PostgreSQL major version as the server. Include `pg_data_proxy_backend.h` from `plugin/include` or the installed extension headers.
The core image includes the public header in `/include`.
Its inline error and JSONB helpers delegate to PostgreSQL. They add no library symbols or callback slots.

The registered C handler returns a `PgDataProxyBackendRoutine` through PostgreSQL's function manager.
The core calls the handler by OID. It performs no separate library-symbol lookup.
The routine contains ABI version 1, its size and the `open`, `fetch` and `close` callbacks.

The core rejects incompatible versions, sizes and missing callbacks before execution.
Both libraries must use the same public header. Rebuild and deploy them together after an ABI change.

```c
PG_FUNCTION_INFO_V1(crm_handler);

Datum crm_handler(PG_FUNCTION_ARGS)
{
    static PgDataProxyBackendRoutine routine = {
        .abi_version = PG_DATA_PROXY_ABI_VERSION,
        .struct_size = (uint32)sizeof(PgDataProxyBackendRoutine),
        .open = open_scan,
        .fetch = fetch_rows,
        .close = close_scan
    };

    PG_RETURN_POINTER(&routine);
}
```

`open(PgDataProxyBackendScan *scan)` receives the authorized request and expected descriptor. Initialize the backend-owned `scan->state` in the callback memory context.
Keep persistent allocations outside SPI procedure contexts. Named SPI portals survive `SPI_finish` and can serve later fetch callbacks.

`fetch(scan, rows, max_rows)` appends at most `max_rows` rows to the core-owned store, using the expected descriptor.
Return false at EOF. Return true only after appending rows, when another fetch might return more.
A full final batch can return true and let the next fetch detect EOF.

`close(scan)` releases the backend state and cursor. The core calls it at EOF, early termination, contention and rescan.
Use PostgreSQL resource owners for error cleanup. The core invokes every callback as the extension owner.
Callbacks must not recursively start another proxy scan.

The core permits one open library backend stream per session. SQL handler cursors do not occupy that slot. Before another proxy scan needs a backend, it drains the open stream and closes its cursor.
The suspended consumer retains its unread rows. Concurrent consumers therefore use buffering instead of overlapping backend results.

C backends must honor the descriptor and batch limit. The request and descriptor remain valid until `close`.
Do not free them or retain them after `close`. Use the supplied row store only during its fetch callback.
Use PostgreSQL errors and cancellation checks inside callbacks. A late error aborts the query after a cursor client might receive earlier rows.

The handler returns the routine without source reads. The core can inspect library contracts during planning and scan initialization.
DuckDB rejects `duckdb.force_execution` during this inspection and again at scan start.
This keeps engine-specific settings outside the core.

Register the C routine with this SQL signature:

```sql
CREATE FUNCTION backends.crm(internal) RETURNS internal
AS '$libdir/pg_data_proxy_crm', 'crm_handler' LANGUAGE c STABLE;
```

Supply the library in the server image and configure `dynamic_library_path` for PostgreSQL to load it.

## Custom extension functions

An extension creates ordinary PostgreSQL functions and grants EXECUTE to its intended roles.
PostgREST exposes functions from its configured schemas as `/rpc/<name>`. The core requires no HTTP registration or PostgREST syntax.
The backend registry identifies scan implementations. It does not register custom SQL functions.

The C ABI runs in one direction: the core invokes backend routines. Extensions import no core-private symbols or core callback table.
Backends execute as trusted owner code. The ABI separates responsibilities, not security domains.

An extension can declare an aggregate and list its name in its backend capabilities.
The planner accepts built-in aggregates and custom aggregates whose owner matches the core extension owner.
Custom aggregates take one exact column followed by constant arguments. The request carries these constants in `arguments`.
The core takes ungrouped empty results from PostgreSQL aggregate metadata.

The DuckDB extension declares `api.approx_count_distinct(anyelement, integer)` and owns its SQL-function wrapper.
The wrapper validates precision, groups and structured filters, then executes an ordinary aggregate query against the foreign table.
It checks schema reach before catalog lookup. The foreign scan performs authoritative table authorization through `data_proxy.access()`.

PostgreSQL checks namespace and table privileges. A denied schema raises `42501` before lookup.
The wrapper returns JSONB through PostgreSQL's `to_jsonb`. Grant callers EXECUTE on both the wrapper and its aggregate.

Filters contain AND-combined objects with exactly `column`, `op` and `value`.
The [function reference](../rpc.md#shared-serving-rpcs) describes their operators and JSON types.

## Declare capabilities

`backends.valid_capabilities` enforces a closed vocabulary of capabilities during registration and direct registry writes.

- `predicates` maps a supported type to exact predicate operators.
- `order` maps a supported type to supported collations.
- `limit` declares limit support.
- `aggregates` lists supported aggregate functions.
- `source_types` maps PostgreSQL types to exact source representations, including bounded decimal templates.

Each selected backend must declare the column representation under its PostgreSQL type.
Matching ignores letter case. For example, `{"numeric":["DECIMAL({p},{s})"]}` accepts exact decimals with precision at most 18.
The scale cannot exceed the precision. The representation must fit the PostgreSQL type modifier.
Missing declarations retain local execution, even when the backend declares the predicate operator.

An empty object declares no pushdown capabilities. Unknown keys, types and operators fail validation.
Install backends and configure credentials outside the registry.

## Request and execution contract

Requests include predicate trees and aggregate output aliases.
The core groups same-backend sources before dispatch and preserves disjoint include/exclude selections.
It forwards owner-published `table.settings` unchanged in each request.

The DuckDB scan reads no core metadata table.
DuckLake attachment requires a nonempty path in the request, never a fallback lookup.
Shared SQL RPCs read core metadata through their declared platform dependency.

Policy always applies below predicates, aggregation and pagination.

The core checks every selected backend's capabilities when the scan starts. Unsupported exact work fails before a handler runs.
PostgreSQL retains base-row predicate rechecks and always sorts the final result.
A backend limit must return its exact top-N candidates. The core never treats backend row order as PostgreSQL pathkeys.

An aggregate request replaces `columns` with the result descriptor.
`aggregate.group_by` maps source columns to output names.
`aggregate.measures` maps functions and source columns to output names. Custom measures also carry constant `arguments`. An empty count column means `count(*)`.

SQL and library backends return native result values, including exact averages.
The DuckDB adapter alone uses private sum/count carriers before PostgreSQL numeric finalization.

`api.approx_count_distinct` requires every selected backend to declare the `approx_count_distinct` aggregate.
The aggregate transition function raises `0A000` (`feature_not_supported`) when execution requires a local aggregate.
The DuckDB extension owns this SQL function and validates its precision option.
The planner prepares the aggregate request. The SQL wrapper converts native rows to JSONB.
The extension uses `datasketches` with the requested precision.

An empty policy produces no backend call. Ungrouped empty aggregates retain PostgreSQL zero/NULL semantics.

The core retains `statement_timeout` and PostgreSQL cancellation rather than a separate timeout setting.
External-call timeouts and cancellation remain mandatory for backend implementations.

## Remove a handler

```sql
SELECT backends.unregister('crm');
```

Removal fails while a foreign table lists the backend in its `backends` option.
Every registry insert, update or delete invalidates cached plans for the plugin's foreign tables through PostgreSQL relcache messages.

## Related pages

[Plugins](plugin.md), [Pushdown](pushdown.md), [Sync](sync.md)
