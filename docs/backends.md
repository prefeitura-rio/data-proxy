# Backend registry

The plugin includes a baked DuckDB backend. Custom SQL and library backends use the private `backends` schema.
PostgREST does not serve this schema. Request roles cannot register handlers or modify the registry.

## Register a handler

The extension owner creates a handler in `backends`. The handler takes one `jsonb` argument and returns `SETOF record`.
It must declare `STABLE`, and its owner must match the owner of `pg_data_proxy`.

```sql
SELECT backends.register(
    'crm',
    'backends.crm(jsonb)'::regprocedure,
    1,
    '{"predicates":{"bigint":["eq","lt"]},"limit":true}'::jsonb,
    '{}'::jsonb
);
```

`data_proxy.backends` stores the name, handler identity, protocol, capabilities, enabled flag and options.
An unknown protocol version fails registration. Protocol 1 is the only supported version.
Registration updates an existing backend but does not enable a disabled backend.

The baked `duckdb` entry has no SQL handler. `data_proxy.duckdb_sources` describes sources inside that backend, including DuckLake and BigQuery.
Only the owner supplies source load statements and scan-function names. A source is not a separate backend.

## SQL handler calls

The core calls a registered SQL handler with one bound `jsonb` request and a column declaration from the trusted query plan.
PostgreSQL checks returned record types against that declaration. An incompatible row fails the request.

Each invocation checks the request protocol and the current registry entry. Disabled backends and changed handler contracts fail before execution.
The core copies registry options into `request.options`, replacing any options in the request.
A NULL policy produces no handler call.

Execution uses the extension owner's database privileges. The core preserves claim settings and restores the caller after success or an error.
A handler must enforce policy, include and exclude selections, exact predicates, ordering, limits and aggregates that its capabilities accept.
A handler must raise an error instead of returning a partial result after failure.
The core preserves the handler's SQLSTATE.

## Declare capabilities

The [capability schema](backend.schema.json) defines the closed vocabulary. `backends.valid_capabilities` enforces that vocabulary during registration and direct registry writes.

- `predicates` maps a supported type to exact predicate operators.
- `order` maps a supported type to supported collations.
- `limit` declares limit support.
- `aggregates` lists supported aggregate functions.
- `snapshot` declares snapshot support.

An empty object declares no pushdown capabilities. Unknown keys, types and operators fail validation.
Options form an owner-supplied JSON object. This sprint defines no backend-secret storage or artifact installer.

## Remove a handler

```sql
SELECT backends.unregister('crm');
```

Removal fails while a foreign table lists the backend in its `backends` option.
Every registry insert, update or delete invalidates cached plans for the plugin's foreign tables through PostgreSQL relcache messages.
