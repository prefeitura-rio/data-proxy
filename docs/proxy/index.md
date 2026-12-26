# Proxy

The proxy stands before PostgREST in the request path. It forwards requests and caches read responses. It does not choose where data comes from: PostgreSQL decides that for every request.

The chart deploys the proxy as OpenResty and connects directly to Redis. Configure it under `proxy` in [Helm Chart](../operations/helm.md#proxy).

## Request flow

The proxy checks Redis first, calls PostgREST on a miss and stores the answer. [Request sequence](../architecture/serving.md#request-sequence) shows the whole read, step by step.

## Choosing the source

Each table declares an ordered `backends` list. PostgreSQL resolves authorized source coverage from publication metadata and sync state.
The core dispatches typed requests to the registered backends. The proxy does not choose a storage engine.

The built-in DuckDB backend reads DuckLake. It rejects other source types.
A missing or disabled backend fails the request. An empty result does not select another source.

The backend applies row policy before reading data. PostgreSQL retains predicate rechecks, joins, sorting and pagination.
See [Query pushdown](pushdown.md) and the [Backend registry](../backends.md).

## Settings

The Helm Deployment sets the proxy settings as `PROXY_*` environment variables. See [Environment Variables](../operations/proxy.md#openresty-proxy) for each variable, its default and its meaning.

`chart/files/config/nginx.conf` lists every variable with an `env` directive, because nginx removes the other variables.

Lua code reads settings only through the table that `config.load` returns:

- `main` loads the table once at start-up, in `init_by_lua`, and passes it down.
- The load collects the text of every variable in one table. It converts and checks that table once with the `config` schema, which also sets the defaults.
- A missing required variable, a value of the wrong type or a value outside the limits stops nginx from starting. The error names the setting.
- The variable is `PROXY_` and the upper-case name of the setting.

`sync.json` sets only the cache time of each table and the paths that are never cached. The proxy checks it with a schema when it starts. The proxy checks other data that it does not create in the same way. This data is the entries that it reads from Redis and the claims of a bearer token.

The schema code works like this:

- The `Schema` class is in `proxy/src/proxy/schemas/schema.lua`.
- The registry is `proxy/src/proxy/schemas/main.lua` (`schemas:register(name, fields)`). When the registry module loads at start-up, it registers every file `proxy/src/proxy/schemas/definitions/<name>.lua` as the schema `<name>`.
- A definition file declares only the fields.
- Code checks data with `schemas.<name>:validate(value)`.

## Pages

- [Query pushdown](pushdown.md) — typed FDW pushdown and PostgreSQL-local execution.
- [Cache](cache.md) — what the proxy stores, the cache key and the lock.
- [Retries and limits](limits.md) — retries of a read, the load limit and the time limits.
- [Table settings](reload.md) — how the proxy takes the table settings from the configuration.
