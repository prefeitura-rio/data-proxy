# pg_data_proxy development

The core serves read-only foreign tables through owner-controlled backends. It contains no DuckDB execution code.
The separate `pg_data_proxy_duckdb` extension consumes the public library ABI.

## Read path

A foreign table requires the `backends` option. It lists entries in source priority order.
Use `duckdb:ducklake` for DuckLake. Bare `duckdb` also selects DuckLake.
The column option `source_type` records the source type. PostgreSQL types define the result contract.

```sql
CREATE FOREIGN TABLE project.orders (
    id bigint OPTIONS (source_type 'BIGINT'),
    name text OPTIONS (source_type 'VARCHAR')
) SERVER data_proxy OPTIONS (backends 'duckdb:ducklake,crm');
```

Sync calls `data_proxy.publish(schema, table, definition)` to create the foreign table, metadata, signature and request-role grant atomically.
The publisher rejects native tables and foreign tables of another FDW. A failed publication preserves the previous table.
`SchemaConfig.source` selects ingestion only. Each table's `backends` list controls reads. The configuration rejects the removed `fallback` flag.

The validator rejects `read_function` and `aggregate_function`. The plugin has no compatibility read path.

1. PostgreSQL plans the scan without reading claims, policies or source rows.
2. The first scan iteration resolves `data_proxy.access(regclass)` as the extension owner.
3. Access checks token permissions and schema access, then returns policy and disjoint source selections.
4. The core groups sources by backend and creates one protocol 1 request for each backend.
5. The core checks each selected registry entry before any backend starts.
6. Each backend fills the scan tuplestore. The scan returns rows only after every selected backend succeeds.

Backend entries with `coverage: "synced"` use published synced coverage. Other entries receive the remaining selection.
Table reads use current rows. Historical table reads have no request interface.
A disabled or unavailable selected backend fails the whole scan. The core restores caller privileges after success or an error.
A NULL policy causes no backend call. Prepared statements and rescans resolve access again with the current claims.
Owner execution restricts `search_path` to `pg_catalog, pg_temp`. It restores caller privileges and GUC state after success or an error.

The planner intersects the configured backends' capabilities before it selects exact work.
It sends supported predicate trees and retains every base-row qualification as a PostgreSQL recheck.
Source types prove exact representations, including decimals with at most 18 digits.
Unknown representations, collations and expressions remain local.

PostgreSQL always sorts and applies the final limit. The plugin never claims pathkeys.
A top-N request requires a complete supported order, a declared unique key and exact input qualifications.
The backend fetch count includes the offset. A local qualification, join, window or distinct operation forbids an unsafe cut.
Sources on different backends append their disjoint top-N candidates before the PostgreSQL sort.
No k-way merge or backend-order validation is necessary because PostgreSQL owns the sort.

Aggregates push only to one backend, with complete exact input qualifications and supported bare grouping keys.
Different backends, aggregate modifiers and unsupported expressions retain PostgreSQL aggregation.
The DuckDB composer unions same-backend sources before aggregation or top-N operations.
It resolves source loaders and scan functions through `backends.duckdb__sources`, including BigQuery.
A missing source definition fails instead of returning partial data.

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
A separate conversion memory context bounds temporary allocations per row. The tuplestore can spill under `work_mem`.

DuckDB returns AVG as exact sum/count text carriers. The C adapter divides them with PostgreSQL numeric functions.
An SQL division beside `duckdb.query` is unsafe because pg_duckdb can translate its numeric casts to fixed decimals.
A denied ungrouped aggregate produces count zero and NULL for the other measures without a backend call.

A SQL handler takes `jsonb` and returns `SETOF record`. The core declares its expected columns from the foreign table.
A library handler receives the expected descriptor and core-owned tuplestore through the public C API.
It appends rows directly. The core counts the tuplestore delta without another store or copy.
Both handler types must enforce policy and selections. They must fail instead of returning a partial result after an error.

See the [backend guide](../backends.md) for registration, capabilities and the public library API.

## Shared RPCs and diagnostics

`api.approx_count_distinct` applies the same execution-time access path as foreign scans.
Every selected backend must declare the approximate-count capability. Missing support raises `PT409`.
The DuckDB extension uses datasketches with precision 4 to 21.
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
| `plugin/extensions/duckdb/src/range.c` | Range validation and DuckDB predicates. |

## Test layout

One real PostgreSQL server runs every suite. It loads the core, the DuckDB plugin, `pg_duckdb` and the baked DuckDB extensions, like the image. The suites are pg_regress and isolation SQL files with expected output, and PostgREST/Hurl files:

```text
plugin/tests/
  regress/       SDK, publication, real DuckDB reads, DuckLake, policy and RPCs
  isolation/     real engine cancellation and timeout forwarding
  shared/
    fixtures/    SDK metadata and fixture authentication
  postgrest/     one flat folder: setup, cases and configuration variants
```

The PostgREST suite tests only PostgREST compatibility. It has one setup, one database and one set of cases. Each case file covers one theme:

| File | Theme |
| --- | --- |
| `select.hurl` | Projection, casts, names, views, NULL stripping and singular responses |
| `filter.hurl` | Operators, `in`, quantifiers and logic trees |
| `time.hurl` | Timestamp filters and time zones |
| `paging.hurl` | `limit`, `offset`, ranges, the response cap and counts |
| `response.hurl` | HEAD, CSV, preferences, profiles, plan, OpenAPI and the transaction preference |
| `relations.hurl` | Embeds, computed fields and aggregates |
| `security.hurl` | Roles, tokens, SQL authorization errors and row policy |

A `config-<variant>.hurl` file belongs to one server setting, and `--variant` selects it. `setup.sql` holds every fixture. `sign.sql` signs the test tokens.

Place a test in the DuckDB stack when execution requires the DuckDB handler or engine.
The suites run the complete production migration chain, including migration 1 and the backend installation in migration 62.
The PostgREST suite compares actual foreign-table results with native twin tables under production authorization.
The pushdown case reads the plan of each query. It checks which predicates, aggregates and orderings reach DuckDB and which stay in PostgreSQL, and it compares the rows with a native copy. It also generates 300 queries and 300 predicate trees and compares them with the native copy.
The failures case scans a foreign table whose DuckLake source is missing or has too few columns. After each failure, a scan of a healthy table must return every row.
A second backend in a test is the real DuckDB handler registered under another name, or a second DuckDB source. No test uses a fake backend.
The extensions case loads every baked DuckDB extension without a download.

### Test tools and coverage

Only PostgreSQL regression tools and PostgREST/Hurl contain test assertions. Nushell prepares fixtures and runs those tools.
Only the PostgREST suite tests HTTP behavior. It runs on the server where the core and every plugin are loaded, against DuckLake foreign tables and their native twins.
PostgreSQL's pgcrypto signs disposable JWTs. The test stack needs no Python JWT helper.

PostgreSQL bundles postgres_fdw. Loopback connections test separate identities, cursor batches, rescans, remote EXPLAIN and reconnects.
Its planner is not an oracle for our planner. It supports writes and remote joins that our read-only wrapper does not offer.
Native tables remain the result oracle.

The isolation specifications coordinate independent sessions through locks and named steps.
The specification waits for a remote FETCH before cancelling the outer postgres_fdw scan.
That cancellation reaches a real DuckDB workload. A fast scan must still work afterward.
No test uses a fixed delay to guess when execution starts. PostgreSQL's isolation runner imposes the watchdog deadline.

### HTTP configurations and lifecycle checks

The fixture loader remains privileged. PostgREST connects as `http_authenticator`, a LOGIN NOINHERIT role with only the required request-role memberships.
JWTs cannot select the loader, an ungranted role or the separate controller role.
The core timeout fixture now configures the serving role, not the loader.

The HTTP runner uses one serving connection in every configuration:

| Variant | Contract |
| --- | --- |
| `default` | Every case file, twice against one initialized database. The default commit behavior ignores transaction preferences. |
| `prepared` | The same two passes with prepared statements, plus a server-side prepared-statement observation |
| `noagg` | Disabled aggregate rejection |
| `noplan` | Disabled plan output and a successful ordinary read |
| `tx` | Read requests accept explicit transaction rollback preferences |
| `ignorepriv` | OpenAPI includes private metadata without granting table access |
| `noopenapi` | Root metadata is disabled while table reads still work |
| `lifecycle` | Publication, relationship changes, NOTIFY, timeout settings and readiness recovery, twice |
| `pool` | A controlled advisory lock exhausts the serving pool while admin health remains available |

Focused commands select one configuration:

```bash
devenv --profile plugin shell -- nu scripts/plugin.nu postgrest --variant prepared
devenv --profile plugin shell -- nu scripts/plugin.nu postgrest --variant lifecycle
```

Shared cases include quantified filters, singular and null-stripped responses, Unicode identifiers, views, computed fields, nested relationships and aggregate casts.
OpenAPI assertions check foreign-table comments, types, filters and read-only operations.
Header checks distinguish exact counts, estimates, response caps, preferences, query cancellation and pool acquisition failures.

Lifecycle and pool checks use a separate localhost control server with its own non-superuser authenticator.
Only its controller role can execute the fixed SECURITY DEFINER fixture actions.
The serving authenticator cannot assume that role. These controls never enter a production schema or image.
The lifecycle test publishes an actual foreign table. The DuckDB stack uses the production publisher.
It checks changed rows, relationships and OpenAPI after NOTIFY, then verifies removal.
A separate control connection changes role settings and restores them after the test.
Cache failure checks deliberately interrupt serving connections, observe readiness failure and verify recovery.

Only asynchronous observation requests use bounded Hurl retry options, such as waiting for a new schema generation or an advisory-lock wait.
Functional cases and mutation requests never use a global retry. No fixed delay guesses when a reload finishes.
Polling requests add variable wire traffic, so lifecycle request totals are not fixed coverage counts.

PostgreSQL signs the additional future-claim, unknown-role, ungranted-role, disabled-subject and audience-array JWT fixtures.
Positive write semantics, pg-safeupdate, alternate test frameworks and production control endpoints remain outside this stack.

## Build and test

`plugin/package.nix` exports two things: the PostgreSQL server `postgres` and the backend extensions `extensions`. The core is internal to the server. The profile exposes the PostgreSQL image as `outputs.images.postgres`. Each extension directory has a validated OCI image `outputs.images.pg_data_proxy_<name>`:

```bash
devenv --profile plugin build outputs.images.postgres outputs.images.pg_data_proxy_duckdb
```

A new directory under `plugin/extensions` needs only a `package.nix` and no registry. `plugin/package.nix` calls the `package.nix` of every directory in `plugin/extensions`. The directory name is the plugin name. `nix/default.nix` passes the result to the profiles as the module argument `plugin`.
The native test PostgreSQL, the profile outputs, the lint build, the tasks `plugin:test:<name>` and `plugin:push:<name>`, the suites of `devenv --profile plugin test`, the local image build and the CI push matrix all read that argument or the directory list.
The suites of an extension need the test tree `plugin/tests/<name>` and an engine entry in `scripts/plugin.nu`. The runner fails with an unknown component until both exist.

Each image depends on its component's format, compiler-warning, clang-tidy and Cppcheck results.
The PostgreSQL image also depends on the core checks. The regression and isolation suites run locally, not in the image build.
These checks remain internal build dependencies, not additional devenv outputs.

Run both complete test stacks:

```bash
devenv --profile plugin test
```

Run the pg_regress and isolation suites, then the PostgREST suite. They need the disposable services:

```bash
devenv --profile plugin up -d
devenv --profile plugin tasks run plugin:test:regress
devenv --profile plugin tasks run plugin:test:postgrest
devenv --profile plugin down
```

The shared runner also accepts individual commands:

```bash
devenv --profile plugin shell -- nu scripts/plugin.nu regress
devenv --profile plugin shell -- nu scripts/plugin.nu postgrest
```

The regress and PostgREST commands own `pg_data_proxy_core`, `pg_data_proxy_regress`, `pg_data_proxy_catalog` and the temporary `pg_data_proxy_isolation` database.
Regression and HTTP commands remove their fixture databases even after failures.

Diffs use `$DEVENV_STATE/plugin/fixtures/results/`, with separate `runtime` and `application` directories.
Run service-backed suites sequentially. Never direct these commands at an application or production database.

## Build hardening

Both libraries build with a stack protector, fortified libc calls, zero-filled local variables, full RELRO, immediate binding and a non-executable stack. `nix/extensions/postgres.nix` lists them in `hardeningEnable`. The Makefile sets the same flags for a build outside Nix. PGXS already adds `-fvisibility=hidden`.

## Planned and estimated counts

The `rows` option supplies the public estimate. The default is 1000. Planning never reads authorized source rows.
The same SQL uses the same public estimate across subjects. Ordinary `EXPLAIN` invokes no backend.

PostgREST `count=planned` uses the count query's top-level `Plan Rows`.
With a `max-rows` cap M, `count=estimated` counts at most M + 1 rows.
It returns the exact count when the result fits within M. Above M, it returns the larger of the bounded count and the estimate.
Without a cap, estimated mode counts the complete result and returns the larger of that count and the estimate.
Use `count=exact` for an exact authorized total.

## Independent packages

`plugin/package.nix` builds the core and the PostgreSQL image. `plugin/extensions/duckdb/package.nix` builds only DuckDB and consumes the public headers.
`nix/extensions/postgres.nix` supplies their common builder, hardening, C checks and calls to `utils.mkImage`.
Each library has one internal header and its own standalone PGXS Makefile.
The root Makefile never builds an extension.

Every plugin image uses `utils.mkImage`, with busybox, CA certificates and the `postgres` user (uid 26). The output is an OCI layout with zstd-compressed layers. The registry and the node runtime must support zstd.
Its `/lib` holds the library and the LLVM bitcode, and `/share/extension` holds the control and SQL files. These are real files, not Nix store links, because CloudNativePG mounts them as extension volumes.
The image is the only way to distribute a plugin. No tarball and no release asset exist.
The PostgreSQL image copies the core from its image. CloudNativePG mounts the DuckDB image as an extension. Neither build compiles anything.
The image loads both libraries. Migration 62 creates the DuckDB extension after its platform schemas and registry exist.

## CI and release

One command tests both plugins in CI:

```bash
devenv --profile plugin test
```

The devenv task graph builds both images and their C checks first. Then it starts native PostgreSQL and object storage, and runs the pg_regress, pg_isolation_regress and Hurl/PostgREST suites on that one server. `devenv test` stops the services itself.
On main, the `push` matrix runs after the tests, with one entry for each extension and one each for the PostgreSQL, jobs and proxy images. Each entry runs `devenv --profile <profile> tasks run <profile>:push:<id>`, for example `plugin:push:duckdb` or `chart:push:jobs`. The task pushes the image with `crane push` to `ghcr.io/<repository>-<id>`. The tag is the short commit hash, and `latest` follows it. The entry signs the image digest with cosign and attests its provenance.
A tag of an image never moves.

The PostgreSQL image is `outputs.images.postgres`. It holds PostgreSQL 18, PostGIS, `pg_duckdb` and the core plugin. It holds no backend plugin, because the chart mounts each backend from its own image. It bakes the DuckDB extensions `ducklake`, `postgres_scanner`, `bigquery` and `datasketches` into `/usr/local/lib/pg_duckdb/extensions`, with the Query.Farm repository file in `/var/lib/postgresql/.duckdb`. The local test `tests.load` in `plugin/tests/default.nix` starts the server, loads the DuckDB plugin through a separate `dynamic_library_path` and loads every DuckDB extension without network. The extension files come from file inputs in `devenv.yaml`, and the install records in `plugin/pg_duckdb/info/` must come from the same download. After `devenv update` of an extension input, run `devenv --profile plugin tasks run pg:init` with an empty `duckdb-extensions` state directory and copy the new `.info` files.
The chart value `plugins` lists the backend plugins, each with the `name` of its PostgreSQL extension and its `image`. `cluster-cnpg.yaml` renders the list as `spec.postgresql.extensions`, so a new backend needs a chart value and no template change.
The control file of the DuckDB plugin sets `module_pathname = 'pg_data_proxy_duckdb'` without `$libdir`, so PostgreSQL finds the library through the `dynamic_library_path` that CloudNativePG extends.
Local builds push the same Nix images to the local registry with `crane push --insecure`. Local tests use native Nix packages instead of these images.

### Compatibility

The core and the DuckDB plugin build against the PostgreSQL 18.7 of the same nixpkgs lock as the PostgreSQL image. A new major version needs a new lock and a new image. The server of the image uses the glibc of that lock, so a database that an older image created can sort text differently. Reindex it, or restore it into a new cluster, before you switch a production cluster.

### Roll back

Redeploy the older images of `cnpg.image` and of every entry of `plugins`. Each image holds the plugin of its commit. Never delete an image or move a tag.

### Native test PostgreSQL

`nix/services/postgres.nix` takes the server of `plugin/package.nix` with every extension added through `postgres.withPackages`, and runs it. It owns only the initialization, the settings and the process. `plugin/pg_duckdb/default.nix` patches the pg_duckdb release binary that `devenv.yaml` locks for x86_64 Linux, and puts the DuckDB extensions in `lib/pg_duckdb/extensions`. It does not compile DuckDB.
A cold Nix cache can require a PostGIS dependency build. Later starts reuse those outputs.
The package files only describe builds. The suites run on the server, not in the image build.

The service initializes a fresh cluster in the profile state directory at each start.
It binds only to localhost, uses UTC and keeps DuckDB secrets inside the disposable cluster.
The server uses the DuckDB extensions and the repository keys that `nix/extensions/duckdb/default.nix` bakes. It downloads nothing and keeps the signature checks on.
The fixtures exercise actual extension installation through the production migrations.
PostgreSQL needs no container runtime.

### ARM

CI builds amd64 only. The plugin has no arm64 evidence yet. Add an arm64 job with its own build, tests and artifact before an arm64 image ships.
