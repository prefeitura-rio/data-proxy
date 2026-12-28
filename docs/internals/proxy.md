# Proxy

**Read this when** you change request forwarding, the cache or a proxy setting.

| Job                  | Code                                                      |
| -------------------- | --------------------------------------------------------- |
| Start-up and handler | `proxy/src/proxy/main.lua`, `proxy/src/proxy/handler.lua` |
| Cache and lock       | `proxy/src/proxy/cache.lua`, `proxy/src/proxy/redis.lua`  |
| Settings             | `proxy/src/proxy/config.lua`, `proxy/src/proxy/schemas/`  |
| Limits               | `proxy/src/proxy/limiter.lua`                             |
| Tests                | `proxy/tests/*_spec.lua`                                  |

The proxy stands before PostgREST in the request path. It forwards requests and caches read responses. It does not choose where data comes from: PostgreSQL decides that for every request.

The chart deploys the proxy as OpenResty and connects directly to Redis. Configure it under `proxy` in [Helm Chart](chart.md#proxy).

## Request flow

The proxy checks Redis first, calls PostgREST on a miss and stores the answer. [Request path](../architecture.md#request-path) shows how the serving components connect.

## Choosing the source

Each table declares an ordered `backends` list. PostgreSQL resolves authorized source coverage from publication metadata and sync state.
The core dispatches typed requests to the registered backends. The proxy does not choose a storage engine.

The built-in DuckDB backend reads DuckLake. It rejects other source types.
A missing or disabled backend fails the request. An empty result does not select another source.

The backend applies row policy before reading data. PostgreSQL retains predicate rechecks, joins, sorting and pagination.
See [Query pushdown](pushdown.md) and the [Backend registry](backends.md).

## Settings

The Helm Deployment sets the proxy settings as `PROXY_*` environment variables. See [Environment Variables](environment.md#openresty-proxy) for each variable, its default and its meaning.

`chart/files/config/nginx.conf` lists every variable with an `env` directive, because nginx removes the other variables.

Lua code reads settings only through the table that `config.load` returns:

- `main` loads the table once at start-up, in `init_by_lua`, and passes it down.
- The load collects the text of every variable in one table. It converts and checks that table once with the `config` schema, which also sets the defaults.
- A missing required variable, a value of the wrong type or a value outside the limits stops nginx from starting. The error names the setting.
- The variable is `PROXY_` and the upper-case name of the setting.

The proxy reads table cache settings and paths that are never cached from the configuration document. It checks the document with a schema when it starts. The proxy checks other data that it does not create in the same way. This data is the entries that it reads from Redis and the claims of a bearer token.

The schema code works like this:

- The `Schema` class is in `proxy/src/proxy/schemas/schema.lua`.
- The registry is `proxy/src/proxy/schemas/main.lua` (`schemas:register(name, fields)`). When the registry module loads at start-up, it registers every file `proxy/src/proxy/schemas/definitions/<name>.lua` as the schema `<name>`.
- A definition file declares only the fields.
- Code checks data with `schemas.<name>:validate(value)`.

## Cache

> **Watch out**
>
> - The proxy never caches an empty answer. An empty answer can mean no access.
> - A sync run of one schema does not empty the cache of another schema.
> - A change of a grant moves `rbac.revision`, and every proxy drops its old answers.

This section explains what the proxy caches and how it builds the cache key. A token with another role never reads an answer that another token cached.

- The proxy stores only non-empty `GET` answers with status 200. An empty answer can mean three things: the caller lacks access, no publication exists or the access policy changed. The proxy never stores it.
- An entry stores the response body and allowed response headers. `X-Cache` tells a hit from a miss.
- OpenResty does not cache ranged, write, oversized or non-JSON responses. A path in `noCachePaths` and its subpaths are never cached. The OpenAPI document at `/` is not cached either, because it changes when PostgREST reloads the schema after a sync run.
- The proxy reads and writes the cache through one Redis endpoint.
- After a sync run, the sync service counts up the data generation of each schema that the run planned. The answers of the other schemas stay in the cache.
- The key has the parts in the table below, and the table also has the counters that keep the cache current.
- When an entry is missing, only one request for that key asks PostgREST. The lock section shows how.

### The cache key

| Key part                                                          | Why it is in the key                                                                                                                                                                  |
| ----------------------------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Method, path and query                                            | They name the request.                                                                                                                                                                |
| Schema profile and representation headers                         | The same path can answer in another schema or format.                                                                                                                                 |
| The scope of the user, or the user, then the schemas and the role | A token with another identity never reads an answer that another token cached. Users with the same grants have the same scope and share their answers.                                |
| The data generation of the schema                                 | The sync service counts it up after a run that planned the schema. The proxy reads the counter of the schema in the path, so a run of one schema does not empty the cache of another. |
| The settings revision                                             | `config.current(query => '{"view":"proxy"}')` contains it in its document. A change of a grant or of the rules moves `rbac.revision`.                                                 |

A trigger on `rbac.revision` queues a `reload_proxy` workflow. The sync worker asks every proxy pod to read the settings. A proxy that takes a new document stops serving the old answers immediately. Examples of such a change are a write to the access policy from the console, and a migration that applies a new `rbac.json`.

Redis keeps the counters as `policy:generation` and `cache:generation:<schema>`. The proxy reads both in one `MGET`.

### The scope

The document of `config.current(query => '{"view":"proxy"}')` lists a scope for each subject of the access policies. The scope is a SHA-256 digest of canonical structured grants. It includes scope, attribute, grant kind, exact value or interval, and all boundary flags.

This separates interval grants from exact values and prevents ambiguous delimiter encodings. Two subjects with the same grants have the same scope, so the proxy puts `scope:<digest>` in the key and they share the answers. A subject that the document does not list gets `sub:<user>`, so the key is its own.

A user name that looks like a digest never reads the entries of a scope, because of the prefixes.

The document has no scopes if a schema reads its rows by another claim than `preferred_username`, because the proxy names a subject by that claim. A change of one grant moves `rbac.revision`, so the next document has new scopes and every answer has a new key. The document grows with the number and length of subjects. Each SHA-256 digest uses 64 hexadecimal characters, before subject names and JSON overhead. The shared dictionary `proxy_settings` has 4 MB. Measure the encoded document and dictionary usage when sizing a deployment.

The revision comes from the document, not from Redis. A flush of the cache, a restart of the proxy and a new proxy pod all leave it right. The proxy finds a change that happened while no proxy ran when it reads the document.

### The lock

Without a lock, a slow entry that expires sends every request for it to PostgREST at the same time. A table that reads the source is an example. The requests fill the connections of PostgREST and the limit of `proxy.maxInflight`, and the proxy then answers 503 for every route.

The proxy calls the first request for a key the leader. The other requests for the same key are followers, and they wait for the leader.

```mermaid
{{#include ../diagrams/cache-lock-sequence.mmd}}
```

- A follower waits up to 30 seconds and reads the entry that the leader stored.
- The lock is `resty.lock`, which OpenResty ships, in the shared dictionary `proxy_locks`. A leader that dies frees the key after 60 seconds.
- The wait is per proxy pod. A request that waits does not count against `proxy.maxInflight`.
- A follower asks PostgREST itself if the leader stored nothing (for example after an error) or if the wait times out.

See [Using the API](../using.md#response-source-and-cache) for the response headers.

## Retries and limits

### Retries

PostgREST fails for a few seconds when PgDog loses a standby. The proxy sends a `GET` or `HEAD` again, up to two times, when PostgREST answers `502`, `503` or `504`, or does not answer. The first retry waits 500 ms and the second waits 1 second.

The client gets the last answer. A write is never sent again, because a second write could change the data twice.

### Load limit

The proxy counts the requests that wait for PostgREST, in one number for all the nginx workers of a pod. When `PROXY_MAX_INFLIGHT` requests already wait, a new request receives `503` with `{"error":"Proxy overloaded"}` and `Retry-After: 1` immediately.

A cached answer never waits for PostgREST, so a full database does not slow it down.

Measure the limit against the database, not the proxy. One PostgreSQL pod with 8 CPU cores answered about 120 selective lookups a second, and more waiting requests only made each of them slower. Set the limit near the number of requests that the database can run immediately (16 to 24). Multiply it by a small factor for the time that a request spends outside the database. Each proxy pod counts its own requests, so the total is the limit times the number of proxy pods.

The proxy waits at most 30 seconds for PostgREST. PostgREST waits at most `postgrest.dbPoolAcquisitionTimeout` seconds (3 by default) for a free database connection before it answers with an error.

## Table settings

The proxy reads table cache lifetimes (`cache_ttl`) and paths that it never caches (`noCachePaths`) from its configuration document.

With `PROXY_CONFIG_URL` set, it takes both from PostgREST: `GET /rpc/current` with the JSON query `{"view":"proxy"}` and the header `Accept-Profile: config`. The function `config.current(query)` builds the document from the configuration tables. It contains table cache settings, policy revision and cache-sharing scopes. All nginx workers of a pod share one copy, and a worker parses it again only when the copy changes.

The proxy needs no credentials for this call. The chart grants the anonymous role the `EXECUTE` right on that one function, and nothing else in the `config` schema. To keep the endpoint inside the cluster, the proxy refuses every request that has the profile `console`, `config` or `access` in `Accept-Profile` or `Content-Profile`. It answers 403. The proxy calls PostgREST for the configuration on its own, so this block does not touch the call.

The initial configuration document comes from `/config/sync.json` when the file exists. The chart does not mount one. Before the first answer of PostgREST, the proxy uses its defaults: the lifetime of `PROXY_CACHE_TTL` and no schema, so every data path answers 404.

The proxy takes a new document in three ways:

| Way                                          | When                                                                                                                                                                      |
| -------------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| At start                                     | Worker 0 asks PostgREST as soon as nginx starts.                                                                                                                          |
| `POST /reload` on the admin port 8081        | The sync workers call it after every change of a configuration table. The answer is `{"changed":true}`, or `changed` is `false` when the proxy already has that document. |
| A check every `PROXY_CONFIG_REFRESH_SECONDS` | Worker 0 asks again, so a proxy that missed a call still catches up.                                                                                                      |

The Istio policy of the proxy allows `POST /reload` on port 8081 and nothing else there. The sync workers have no sidecar, so the rule cannot name them. The gateway never routes to that port, so only the cluster reaches it.

A trigger on the three configuration tables queues a `reload_proxy` workflow. A burst of edits shares one waiting reload, and a change during a reload queues the next one. The worker resolves the headless Service `<release>-proxy-admin` to the address of every proxy pod and sends the request to each one. If a pod fails, DBOS repeats the step.

A document that does not match the schema, or an unreachable PostgREST, changes nothing. The proxy keeps the last good settings, and `POST /reload` answers 502 with the reason. `POST /reload` answers 409 when `PROXY_CONFIG_URL` is not set, and 405 for any other method.

The admin port has no authentication, so no ingress may route it.

## Lua dependencies and types

The proxy declares its runtime and test dependencies in `proxy/package.nix`. The root `devenv.lock` pins nixpkgs and the tableshape source input, and nixpkgs builds tableshape with `buildLuarocksPackage` from its `rockspec`. OpenResty supplies its own runtime modules, so inspect those before adding another dependency.

The shell and native OpenResty processes use the same runtime Lua libraries as the image. The unit-test environment adds Busted[^busted], Luassert and lua-cjson. The image excludes those test dependencies.

Build the proxy image with `devenv --profile proxy build outputs.images.proxy`[^devenv]. CI publishes it through the same image matrix as the plugins and jobs.

The environment supplies Nix-backed types through `LPEG_TYPES`, `PENLIGHT_TYPES`, `OPENRESTY_TYPES`, `BUSTED_TYPES` and `LUASSERT_TYPES`. Necessary local dependency contracts and module interfaces have adjacent `.d.lua` files. The schema registry loads definitions from `proxy/src/proxy/schemas/definitions/`. Keep matching registry declarations with those definitions.

Run each proxy check from `proxy/` inside the proxy or default devenv shell:

```bash
selene src tests
stylua --check src tests
lua-language-server --check=.
```

The root `.luarc.json` configures `.nvim.lua` and excludes component directories. A root LuaLS[^luals] check does not replace the proxy check.

Use `stylua src tests`[^stylua] to format files. Selene[^selene] owns linting, and `proxy/openresty.yaml` describes LuaJIT, OpenResty and Busted globals. LuaLS owns type checks. Its strict settings follow the environment-backed configuration in `.luarc.json`. `LLS_CHECK_LEVEL=Hint` includes every diagnostic level. `LLS_LOG_PATH` and `LLS_META_PATH` keep generated files under devenv state.

The Lua specs run inside OpenResty through `proxy/tests/run.lua`, and they start no service. Run `devenv --profile proxy test`, or run `resty tests/run.lua`[^resty] from `proxy/` inside the proxy shell, with the `--shdict` options of `proxy/devenv.nix`. Nix supplies the interpreters and the dependency paths. No dependency install task runs when the shell starts.

## Token roles and cached responses

The cache key includes the role, so a token with another role never reads an answer that the cache stored for the old role.

## Interval cache identity

Cache-sharing identities include the grant kind, type, endpoints and boundary flags. A canonical structured SHA-256 digest distinguishes exact grants from intervals. Different intervals cannot reuse another subject's authorized cached answer. Grant changes advance the policy revision and queue the proxy reload workflow.

## Configuration projections

## The configuration schema

The configuration lives in the schema `config`. The console and the Terraform provider use the same endpoints. The schema `syncs` keeps the run views, the schedules and their controls. Send `Accept-Profile: config` and `Content-Profile: config` for these objects:

| Object                                        | Place                                      |
| --------------------------------------------- | ------------------------------------------ |
| tables `projects`, `schemas`, `tables`, `rls` | `config`                                   |
| view `catalog`                                | `config`                                   |
| audit table                                   | `config.audit`                             |
| configuration RPC                             | `GET /rpc/current` and `POST /rpc/current` |
| row-rule RPC                                  | GET and POST `/rpc/rules`                  |
| data source of the Terraform provider         | `data_proxy_audit`                         |

The audit records the projects too, with an empty schema name. The database reserves the project name `config`.

### One configuration resource

Internal PostgREST serves `GET /rpc/current` and `POST /rpc/current` with the `config` profile. The public data proxy refuses this profile.

| Request                                                              | Result                                                                                     |
| -------------------------------------------------------------------- | ------------------------------------------------------------------------------------------ |
| GET with no query                                                    | Full configuration grouped by project, within the caller's scope. Includes empty projects. |
| GET with `query={"view":"full","project":"sales","schema":"orders"}` | The same document restricted to the named project and short schema name.                   |
| GET with `query={"view":"proxy"}`                                    | Cache settings, policy revision and cache-sharing scopes. No source settings or row rules. |
| POST with `{"document": {"projects": {}}}`                           | Import the document in one transaction.                                                    |

URL-encode the JSON query:

```bash
curl --get "${POSTGREST_URL}/rpc/current" \
  --header 'Accept-Profile: config' \
  --data-urlencode 'query={"view":"proxy"}'
```

Queries accept only `view`, `project` and `schema`, with string values. The proxy view accepts no project or schema filter. Unknown keys, invalid types and unknown views fail. Filters never expand a token's scope.

Full reads require `read_config`. Anonymous requests must explicitly select the restricted proxy view. Imports require `import_config` and the existing configuration write permissions. Imports reject queries, cache metadata and unknown top-level fields. Imports require project-grouped documents and reject the top-level `schemas` form. Imports never delete omitted schemas or tables.

`/console/config/export` calls this GET endpoint with the user's token and downloads its response as `sync.json`. Set `preview: true` on POST `/rpc/current` to preview the import. Both modes return `{preview, changes}`. Preview leaves configuration, audit rows and queued workflows unchanged.

See the [RPC reference](../rpc.md) for resource names, commands and arguments.

## Configuration query options

### Read the configuration

Send GET `/rpc/current` with `Accept-Profile: config`. Without arguments, it returns the configuration that your token can access, grouped by project.

The `query` parameter takes the filters `project` and `schema`. The [RPC reference](../rpc.md#read-the-configuration) describes them. This page adds the field `view`. It takes `full` (the default) or `proxy`.

| View    | Result                                                                                 | Required permission |
| ------- | -------------------------------------------------------------------------------------- | ------------------- |
| `full`  | Configuration for the projects and schemas that your token can access.                 | `read_config`       |
| `proxy` | Cache lifetimes and settings that determine which requests can share cached responses. | No token required.  |

To read the proxy view, send `query={"view":"proxy"}` explicitly. This view accepts no `project` or `schema` filters. See [the configuration resource](../using.md#one-configuration-resource) for URL encoding.

[^busted]: <https://lunarmodules.github.io/busted/>

[^devenv]: <https://devenv.sh/>

[^luals]: <https://luals.github.io/>

[^resty]: <https://github.com/openresty/resty-cli>

[^selene]: <https://github.com/Kampfkarren/selene>

[^stylua]: <https://github.com/JohnnyMorganz/StyLua>

## Related pages

[Serving](serving.md), [Environment](environment.md)
