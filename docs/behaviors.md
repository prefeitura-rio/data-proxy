# Behaviors to expect

These behaviors can surprise callers and operators. Each entry links to the reference for that behavior.

## 1. Source changes are not immediately visible

A source write does not immediately update the served copy. Sync publication, catalog replication and cached responses affect when readers see the change.

See [Sync architecture](architecture.md#sync-layer) and [Cache](internals/proxy.md#cache).

## 2. A read can precede replication of a write

A request can reach a standby before it replays the preceding write. Use the write response when you need the changed rows immediately.

See [Connection routing](internals/topology.md#connection-routing).

## 3. Identity-provider changes do not update an issued token

Disabling a user or changing its identity-provider role does not change an existing token. It remains valid until expiry, but database access-policy changes follow a separate revocation path.

See [Tokens](tokens.md#token-lifetime).

## 4. A missing token can produce 403 instead of 401

With ingress authentication enabled, the gateway refuses protected requests without a token before they reach PostgREST. The response is `403 RBAC: access denied`.

See [Expected results](security.md#request-results) for public endpoints and token errors.

## 5. A valid request can return an empty list

A valid request can return `200 []` when filters match nothing or the row policy exposes no rows. An empty result alone does not identify an authentication failure.

See [Expected results](security.md#request-results).

## 6. A planned count is not an exact total

Foreign scans default to a public estimate of 1000 rows. A planned count can differ from the number of rows that the caller can read.

Use `count=exact` when a client needs an exact total. See [Counts](using.md#counts).

## 7. A unique key is a declaration

Setting `config.tables.unique_key` asserts that the column is unique and never NULL. The declaration does not check source rows, and backend limit pushdown relies on it.

See [Predicates and ordering](internals/sync.md#table-fields).

## 8. A running sync keeps its configuration snapshot

Each sync run reads the database configuration once at its start. Later edits apply to subsequent runs.

See [Sync](sync.md).

## 9. Deleting a configured table or schema removes its stored copy

Deleting its configuration queues cleanup of its stored data and metadata. The source table remains unchanged.

See [Remove a table or a schema](console.md#remove-a-table-or-a-schema).

## 10. An import does not delete absent tables or schemas

A configuration import inserts or updates the entries in the document. Omitting a table or schema does not remove it from the database.

See [The configuration endpoint](internals/console.md#the-configuration-endpoint).

## 11. Change-feed cursors expire

Snapshot retention can remove the history that a cursor needs. An expired cursor returns 404, and the consumer must rebuild from current rows before obtaining a new cursor.

See [DuckLake change feed](using.md#ducklake-change-feed) and [Snapshot retention](sync.md#snapshot-retention).

## 12. Ordinary administrators remain inside one project

The project in the request path must match a project-bound token, even for administrators. Use a platform token with project `*` for cross-project access.

See [Request routing](using.md#request-routing).

## 13. A cursor can receive rows before a later failure

SQL and library handlers return batches. Handler internals can still materialize intermediate results. A cursor client can receive rows before a later backend or conversion fails.
The error aborts the query. It does not make the earlier rows a complete result.

PostgREST aggregates rows before sending the HTTP response. HTTP callers do not receive these cursor batches.

Another proxy scan drains the open backend stream before it starts. Direct calls to `duckdb.query()` do not trigger that draining and can fail.
Close the proxy cursor before issuing unrelated DuckDB queries in the same session.
See the [executor contract](internals/plugin.md#executor-contract).

## 14. DuckDB proxy scans cannot start in a subtransaction

A SAVEPOINT or a PL/pgSQL EXCEPTION block creates a subtransaction. Starting a DuckDB proxy scan there raises SQLSTATE `0A000`.
This restriction applies to both cold and warm sessions. Start the scan outside the subtransaction.

If a first FETCH fails inside a savepoint, PostgreSQL marks that cursor as failed.
ROLLBACK TO does not make the failed cursor usable again. Close it and declare a new cursor.
A missing backend portal raises SQLSTATE `34000` and also requires a new cursor.

## 15. Registry changes affect new scans

A scan validates all selected backends before opening any handler. It retains the registry state from its snapshot while a cursor remains open.
Disabling a backend does not revoke a running cursor. New scans and rescans observe the changed registry state.
The core still validates handler function contracts at dispatch.
