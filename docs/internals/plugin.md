# `pg_data_proxy` development

**Read this when** you change the foreign data wrapper, the planner, the backend dispatch, the plugin build, a plugin test or CI for `plugin/`. The [Modules](#modules) table lists the file for each job.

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
4. The core groups sources by backend and creates one request for each backend.
5. The core checks each selected registry entry before any backend starts.
6. SQL and library handlers return batches in source order. A later backend error aborts the query, but cursor clients can receive earlier rows.

Backend entries with `coverage: "synced"` use published synced coverage. Other entries receive the remaining selection.
`data_proxy.access` merges adjacent and overlapping synced ranges on supported column types before the backend call.
Reversed bounds raise an error. See [Synced ranges](pushdown.md#synced-ranges).
Table reads use current rows.

Historical table reads have no request interface.
A disabled or unavailable selected backend fails the whole scan at initialization. Registry state follows the scan snapshot.
New scans and rescans validate current registry state. Function-contract checks remain live at dispatch. The core restores caller privileges after success or an error.

A NULL policy causes no backend call. Prepared statements and rescans resolve access again with the current claims.
Owner execution restricts `search_path` to `pg_catalog, pg_temp`.

The planner intersects the configured backends' capabilities before it selects exact work.
It sends supported predicate trees and retains every base-row qualification as a PostgreSQL recheck.
Source types prove exact representations, including decimals with at most 18 digits.
Unknown representations, collations and expressions remain local.

PostgreSQL always sorts and applies the final limit. The plugin never claims pathkeys.
An ordered top-N request requires a complete supported order, a declared `unique_key` and exact input qualifications.
Sync takes the declaration from `config.tables.unique_key` and publishes it as a foreign-table option.
The declared column must be unique and never NULL. The owner asserts this property.

An unordered LIMIT includes OFFSET and needs no unique key when every qualification is exact on one plain relation.
Local filters, DISTINCT, grouping, windows and set operations forbid this cut.

The backend fetch count includes the offset. A local qualification, join, window or distinct operation forbids an unsafe cut.
Sources on different backends append their disjoint top-N candidates before the PostgreSQL sort.

No k-way merge or backend-order validation is necessary because PostgreSQL owns the sort.
Equality joins can use parameterized foreign paths for exact columns. PostgreSQL replaces outer-row references with execution-time parameters and retains local rechecks.
The binder evaluates these parameters as the caller, before owner execution.

Aggregates push only to one backend, with complete exact input qualifications and supported bare grouping keys.
Different backends, aggregate modifiers and unsupported expressions retain PostgreSQL aggregation.
The DuckDB composer unions same-backend sources before aggregation or top-N operations.

It resolves source loaders and scan functions through `backends.duckdb__sources` by connection name.
The extension seeds only `ducklake`. Provisioning supplies named connections, including those with the BigQuery adapter.
A missing source definition fails instead of returning partial data. See [Named source connections](backends.md#named-source-connections).

## Public startup costs

The `startup_cost` option sets a public per-scan startup estimate in PostgreSQL cost units, not milliseconds.
A foreign-table option overrides its server option. Both require finite, nonnegative numbers without surrounding whitespace.
The planner applies the same startup cost to plain, parameterized and aggregate paths. Private row counts never enter calibration or planning.

```sql
ALTER SERVER data_proxy OPTIONS (ADD startup_cost '1500');
ALTER FOREIGN TABLE project.orders OPTIONS (ADD startup_cost '2500');
```

Calibrate from a warm release-build scan and a native sequential scan on the same server.
Divide the proxy scan latency by the native scan's execution time per planner cost unit.
Use repeated warm runs. The default is 4300 cost units, not 4300 milliseconds.

Local release measurements gave 10.3–10.5 ms per scan and a calibrated startup estimate of 4250–4285 cost units.
The default rounds this estimate upward. Use public options for a different deployment.

Each returned row also adds 0.14 public cost units beyond PostgreSQL CPU costs.
A warm one-million-row release scan took 358 ms. After startup and native CPU costs, its transfer estimate rounds upward to 0.14.
This models result transfer and conversion without reading private counts during planning.

## Executor contract

Requests carry `table`, `columns`, `sources` and `policy`.
Optional `predicates`, `order`, `limit` and `aggregate` fields describe exact work. Numeric values travel as strings.

The table reference and `table.settings` come from owner-published metadata.
The DuckDB C scan reads only the request and its own source registry, never core metadata or access functions. Each source contains its name, reference, include selections and exclude selections.

The policy remains structured JSON data, never caller-supplied SQL.

The DuckDB library backend composes SQL in C and attaches the owner-published DuckLake catalog.
It quotes identifiers and values separately. Include, exclude and policy conditions apply inside every source scan, before the union.

The DuckDB adapter automatically selects native transport from each cursor column's actual type.
PostgreSQL performs checked native coercions and applies scalar type modifiers, including differing numeric and timestamp precision.
Numeric sources truncate toward zero with `numeric_trunc` before PostgreSQL applies the checked integer cast.
Columns without a supported native conversion retain PostgreSQL text input.
The [conversion table](../using.md#column-conversion) lists supported types and limitations, including nanosecond truncation.

A direct PostgreSQL destination receiver consumes tuple slots without an intermediate SPI row table.
The receiver reads all attributes once and copies converted values into the batch store.
A separate conversion memory context bounds temporary allocations per row.

Library scans fetch at most 1024 rows per batch. pg_duckdb permits only one open DuckDB result per session.
Before another proxy scan starts, the core drains the open stream into its own unread-row store and closes its backend cursor.
The suspended scan then reads that store, which can spill under `work_mem`.

SQL handlers also use batched cursors. PostgreSQL and handler internals can still materialize intermediate results.
SQL function wrappers can still materialize their results.
User calls to `duckdb.query()` do not trigger draining and can fail while a proxy stream remains open.

Internal cursors stay invisible in `pg_cursors`, so that view does not list their composed SQL. Visibility is not a session access-control boundary.
When proxy scans overlap, joins and embeds can drain one side into a store. They do not guarantee single-scan streaming.

Rescans close the old stream and resolve access again. Transaction and memory-context cleanup remove session references to failed streams.
PostgreSQL resource owners release backend portals after errors. Plain scans avoid a complete row store, but sorts, joins and JSON aggregation can still buffer results.

AVG carries the sum as `numeric` and the count as `bigint`. The C adapter divides them with PostgreSQL numeric functions.
An SQL division beside `duckdb.query` is unsafe because pg_duckdb can translate its numeric casts to fixed decimals.
Denied ungrouped aggregates use their PostgreSQL initial values or NULL without a backend call.

A SQL handler takes `jsonb` and returns `SETOF record`. The core declares its expected columns from the foreign table.
A library handler receives the request and expected descriptor through the public C API. Its fetch callback receives the core-owned batch store.

It appends rows directly. The core counts each batch and accumulates backend row counts for EXPLAIN ANALYZE.
Both handler types must enforce policy and selections.

They must raise errors instead of treating failures as successful completion. A streaming cursor can expose rows before a later error.

See the [backend guide](backends.md) for registration, capabilities and the public library API.

## Extension functions and diagnostics

`api.approx_count_distinct` belongs to the DuckDB extension. Its SQL wrapper accepts explicit schema, table, column, groups, precision and structured predicates.
It executes a custom PostgreSQL aggregate through the normal FDW upper path and converts the result to JSONB.
The core uses the same execution-time access path as other foreign scans.
PostgREST exposes the SQL function automatically. The core contains no HTTP header handling or PostgREST filter parser.

The aggregate requires exact pushdown. Unsupported columns, filters or backends cause local execution to raise `0A000` (`feature_not_supported`).
Schema reach failures raise `42501` before catalog lookup.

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
| `plugin/Makefile`, `plugin/package.nix`, `nix/lib/plugin.nix` | Build definitions. |
| `plugin/tests/regress/`, `plugin/tests/isolation/`, `plugin/tests/postgrest/` | Tests. |
| `scripts/plugin.nu` | Commands. |
| `plugin/src/pg_data_proxy.h` | The core internal header. |
| `plugin/extensions/duckdb/src/pg_data_proxy_duckdb.h` | The DuckDB library internal header. |
| `plugin/include/pg_data_proxy_backend.h` | The public ABI and source-only PostgreSQL error and JSONB helpers. |
| `plugin/src/fdw.c` | Planner callbacks, EXPLAIN and public estimates. |
| `plugin/src/plan.c` | Capabilities, exact predicates, bound values and safe top-N requests. |
| `plugin/src/upper.c` | Single-backend grouping and aggregate paths. |
| `plugin/src/options.c` | Foreign-table and column options. |
| `plugin/src/scan.c` | Query-owned tuples, iteration and rescan state. |
| `plugin/src/registry.c` | Owner execution, registry checks and routine resolution. |
| `plugin/src/stream.c` | Request grouping, stream lifecycle and the SQL-handler adapter. |
| `plugin/extensions/duckdb/src/duckdb.c` | Routine handler and cursor lifecycle. |
| `plugin/extensions/duckdb/src/source.c` | Source loaders, catalog identities, setup and attachment. |
| `plugin/extensions/duckdb/src/transport.c` | Type conversions, row shapes and the tuple receiver. |
| `plugin/extensions/duckdb/pg_data_proxy_duckdb--1.0.0.sql` | Extension functions and the custom aggregate. |
| `plugin/extensions/duckdb/src/compose.c` | Source scans, predicates, unions, aggregates and top-N SQL. |
| `plugin/extensions/duckdb/src/policy.c` | The closed policy grammar and typed rendering. |
| `plugin/extensions/duckdb/src/interval.c` | Interval validation and DuckDB predicates. |

## Planned and estimated counts

The `rows` option supplies the public estimate. The default is 1000. Planning never reads authorized source rows.
The same SQL uses the same public estimate across subjects. Ordinary `EXPLAIN` invokes no backend.

The count modes are in [Counts](pushdown.md#counts).

## Build and test

`plugin/package.nix` exports the PostgreSQL server `postgres` and the backend packages `pg_data_proxy_extensions`. The core is internal to the server. The profile exposes the PostgreSQL image as `outputs.images.postgres`. Each extension directory has a validated OCI image `outputs.images.pg_data_proxy_<name>`:

```bash
devenv --profile plugin build outputs.images.postgres outputs.images.pg_data_proxy_duckdb
```

`plugin/package.nix` calls the `package.nix` of every directory in `plugin/extensions`. The directory name is the plugin name.
Add one `IMAGES` entry in `scripts/lib.nu` for each published backend, with ID `pg_data_proxy_<name>` and profile `plugin`.
Local builds and the CI matrix reject a backend directory without an entry. They share this list with chart release planning and image pins.

`nix/profiles/base.nix` passes the result to the profiles as the module argument `plugin`.
Build outputs, lint checks and image push tasks derive from the extension list. Native PostgreSQL uses packages from the same build definitions.

`scripts/plugin.nu` runs the suites in `plugin/tests/regress`, `plugin/tests/isolation` and `plugin/tests/postgrest`.

Each image depends on its component's format, compiler-warning, clang-tidy[^clang-tidy] and Cppcheck[^cppcheck] results.
The PostgreSQL image also depends on the core checks. The regression and isolation suites run locally, not in the image build.
These checks remain internal build dependencies, not additional devenv[^devenv] outputs.

Checks run on source copies and retain PostgreSQL warning exceptions with documented reasons.
Builds reject references to Nix store paths, so the libraries also load in the PostgreSQL image.
`plugin:lint:c` builds the validated images.

Run both complete test stacks:

```bash
devenv --profile plugin test
```

Run the `pg_regress`[^pg-regress] and isolation suites, then the PostgREST suite. They need the disposable services:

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

### Session setup

The DuckDB backend applies allocator settings and base extension loads before each scan.
This also initializes a fresh instance after `CALL duckdb.recycle_ddb()`.
A saved-plan prototype and an instance-marker cache failed their release-build performance gates, so the backend uses neither.
Source loaders still execute on every scan. Attachment validation and the conditional `datasketches` check also remain per scan.

DuckLake attachment aliases include the schema and a digest of the data path.
A changed path therefore cannot silently reuse an attachment with old parameters. The supplied path must match the DuckLake catalog configuration.

Native test databases use C collation and UTF8 encoding, matching the production defaults.
The public default row estimate remains 1000. Sync does not publish private row counts.

### Runtime checks

Native test servers use UBSan[^ubsan] builds of the core and every backend.
A sanitizer diagnostic terminates the backend process and fails the suite. Release images use builds without sanitizer instrumentation.
Each sanitizer build checks its library for instrumentation.

### Editor setup

The C code uses Kernighan and Ritchie style with four-space indentation and a limit of 120 columns. Only function braces occupy separate lines. For explicit formatting, run `clang-format -i`[^clang-format] with the source filenames you want to change. The formatter reads `plugin/.clang-format`. `.clang-tidy` defines the analysis policy.

Editors need a compilation database. Write it with `devenv --profile plugin tasks run plugin:compdb`. The task records both standalone Makefile builds and cleans their objects. No check reads `plugin/compile_commands.json`, and Git ignores it.

Missing tools fail the build and nothing downloads them. Nix supplies the PostgreSQL SDK, Clang tools and Cppcheck.

## Build hardening

Both libraries build with a stack protector, fortified `libc` calls, zero-filled local variables, full RELRO, immediate binding and a non-executable stack. `nix/lib/plugin.nix` lists them in `hardeningEnable`. The Makefile sets the same flags for a build outside Nix. PGXS[^pgxs] already adds `-fvisibility=hidden`.

## Independent packages

`plugin/package.nix` builds the core and PostgreSQL. `plugin/extensions/duckdb/package.nix` builds only the DuckDB backend and consumes the public headers.
`nix/lib/plugin.nix` supplies their common builder, hardening and C checks.
`nix/images.nix` assembles the PostgreSQL and backend images from these packages.
Each library has one internal header and its own standalone PGXS Makefile.
The root Makefile never builds an extension.

Every plugin image uses `nix/lib/image.nix`, with `busybox`, CA certificates and the `postgres` user (`uid` 26). The output is an OCI layout with zstd-compressed layers. The registry and the node runtime must support zstd.

Its `/lib` contains the library and the LLVM bitcode, and `/share/extension` contains the control and SQL files. These are real files, not Nix store links, because CloudNativePG mounts them as extension volumes.
The image is the only way to distribute a plugin.

No tarball and no release asset exist.
The PostgreSQL image includes the compiled core package. CloudNativePG mounts the DuckDB image as an extension.

Image assembly uses the compiled libraries without recompiling them.
The image loads both libraries. Migration 62 creates the DuckDB extension after its platform schemas and registry exist.

## Test layout

One real PostgreSQL server runs every suite. It loads the core, the DuckDB plugin, `pg_duckdb` and the baked DuckDB extensions, like the image. The suites are `pg_regress` and isolation SQL files with expected output, and PostgREST/Hurl[^hurl] files:

```text
plugin/tests/
  regress/       SDK, publication, real DuckDB reads, DuckLake, policy and RPCs
  isolation/     real engine cancellation and timeout forwarding
  streaming/     native cancellation after the first batch on the application fixture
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

A `config-<variant>.hurl` file belongs to one server setting, and `--variant` selects it. `setup.sql` contains every fixture. `sign.sql` signs the test tokens.

Place a test in the DuckDB stack when execution requires the DuckDB handler or engine.
The suites run the complete production migration chain, including migration 1 and the backend installation in migration 62.
The PostgREST suite compares actual foreign-table results with native twin tables under production authorization.

The pushdown case reads the plan of each query. It checks which predicates, aggregates and orderings reach DuckDB and which stay in PostgreSQL, and it compares the rows with a native copy. It also generates 300 queries and 300 predicate trees and compares them with the native copy.

The failures case scans a foreign table whose DuckLake source is missing or has too few columns. After each failure, a scan of a healthy table must return every row.
A second backend in a test is the real DuckDB handler registered under another name, or a second DuckDB source.

No test uses a fake backend.
The extensions case loads every baked DuckDB extension without a download.
Regression fixtures contain native reference rows, authentication helpers and publication helpers. They contain no separate SQL request renderer.

### Output and diagnostics

The runner prints a stage banner before each regression or isolation suite and one result line per test.
PostgREST banners identify the configuration variant and pass. A failed regression prints its complete diff before database cleanup.

```text
== runtime ==
ok 1         - duckdb                                    157 ms
ok 2         - matrix                                   1432 ms
== application ==
ok 1         - install                                   253 ms
```

PostgreSQL retains full diagnostics in `$DEVENV_STATE/pg/log/postgresql.log`. Bootstrap output goes to `$DEVENV_STATE/pg/startup.log`.
SeaweedFS[^seaweedfs] retains its logs in `$DEVENV_STATE/s3/log` and sends only errors to the terminal.
These paths use `.devenv/test-state` during component tests. Interactive shells use the component profile's state directory.

Regression results remain under `$DEVENV_STATE/plugin/fixtures/results`. Standalone isolation results remain under `$DEVENV_STATE/plugin/isolation`.

### Test tools and coverage

Only PostgreSQL regression tools and PostgREST/Hurl contain test assertions. Nushell[^nushell] prepares fixtures and runs those tools.
Only the PostgREST suite tests HTTP behavior. Its server loads the core and every plugin. The suite compares DuckLake foreign tables with their native twins.

PostgreSQL's `pgcrypto` signs disposable JWTs. The test stack needs no Python JWT helper.

PostgreSQL bundles `postgres_fdw`. Loopback connections test separate identities, cursor batches, rescans, remote EXPLAIN and reconnects.
Its planner is not an oracle for the `pg_data_proxy` planner. It supports writes and remote joins that `pg_data_proxy` does not implement.
Native tables remain the result oracle.

The isolation specifications coordinate independent sessions through locks and named steps.
The specification waits for a remote FETCH before cancelling the outer `postgres_fdw` scan.
That cancellation reaches a real DuckDB workload. A fast scan must still work afterward.
No test uses a fixed delay to guess when execution starts. PostgreSQL's isolation runner imposes the watchdog deadline.

### HTTP configurations and lifecycle checks

The fixture loader remains privileged. PostgREST connects as `http_authenticator`, a LOGIN NOINHERIT role with only the required request-role memberships.
JWTs cannot select the loader, an ungranted role or the separate controller role.
The timeout fixture configures the serving role.

The HTTP runner uses one serving connection in every configuration:

| Variant | Contract |
| --- | --- |
| `default` | Every case file, twice against one initialized database. The default commit behavior ignores transaction preferences. |
| `prepared` | The same two passes with prepared statements, plus a server-side prepared-statement observation |
| `noagg` | Disabled aggregate rejection |
| `noplan` | Disabled plan output and a successful ordinary read |
| `tx` | Read requests accept explicit transaction rollback preferences |
| `ignorepriv` | OpenAPI includes private metadata without granting table access |
| `noopenapi` | The server disables root metadata and permits table reads |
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
The serving authenticator cannot assume that role.

These controls never enter a production schema or image.
The lifecycle test publishes an actual foreign table. The DuckDB stack uses the production publisher.

It checks changed rows, relationships and OpenAPI after NOTIFY, then verifies removal.
A separate control connection changes role settings and restores them after the test.
Cache failure checks deliberately interrupt serving connections, observe readiness failure and verify recovery.

Only asynchronous observation requests use bounded Hurl retry options, such as waiting for a new schema generation or an advisory-lock wait.
Functional cases and mutation requests never use a global retry. No fixed delay guesses when a reload finishes.
Polling requests add variable wire traffic, so lifecycle request totals are not fixed coverage counts.

PostgreSQL signs the additional future-claim, unknown-role, ungranted-role, disabled-subject and audience-array JWT fixtures.
Positive write semantics, pg-safeupdate, alternate test frameworks and production control endpoints remain outside this stack.

## CI and release

One command tests both plugins in CI:

```bash
devenv --profile plugin test
```

The devenv task graph builds both images and their C checks first. Then it starts native PostgreSQL and object storage, and runs the `pg_regress`, `pg_isolation_regress`[^pg-isolation-regress] and Hurl/PostgREST suites on that one server. `devenv test` stops the services itself.

On main, the `push` matrix runs after the tests. It includes every backend extension and the PostgreSQL, jobs, proxy, console and sync images. Each entry runs `devenv --profile <profile> tasks run <profile>:push:<id>`, for example `plugin:push:pg_data_proxy_duckdb` or `chart:push:jobs`.

The task pushes the image with `crane push`[^crane] to `ghcr.io/<repository>-<id>`. The tag is the short commit hash, and `latest` follows it. The entry signs the image digest with cosign[^cosign] and attests its provenance.

Commit tags never move. PostgreSQL commit tags have the prefix `18-`.

The PostgreSQL image is `outputs.images.postgres`. It contains PostgreSQL 18, PostGIS, `pg_duckdb` and the core plugin. The chart mounts each backend from its own image.

The shared DuckDB extension registry lives in `nix/extensions/duckdb/`, including the matching `.info` files and repository metadata. `plugin/pg_duckdb/default.nix` installs the selected bundle. The native suites in `scripts/plugin.nu` verify backend loading and DuckDB extensions without network downloads.

The chart value `dataProxy.plugins` lists backend plugins with the extension `name`, `image` and plugin-owned `config`.
It requires `pg_data_proxy_duckdb`. `cluster-cnpg.yaml` renders extension names and images as `spec.postgresql.extensions`.
The chart renders every plugin configuration in the `<release>-plugins` ConfigMap and mounts it at `/plugins`. See [Plugin values](chart.md#plugin-values) for backend configuration and the fixed `sync.duckdb` worker settings.
The control file of the DuckDB plugin sets `module_pathname = 'pg_data_proxy_duckdb'` without `$libdir`, so PostgreSQL finds the library through the `dynamic_library_path` that CloudNativePG extends.

Local builds push the same Nix images to the local registry with `crane push --insecure`. Local tests use native Nix packages instead of these images.

### Build and storage requirements

The core and the DuckDB plugin build against the PostgreSQL 18.7 of the same nixpkgs lock as the PostgreSQL image. A new major version needs a new lock and a new image. The server of the image uses the glibc of that lock, so a database that an older image created can sort text differently. Reindex it, or restore it into a new cluster, before you switch a production cluster.

### Rollback

Restore matching PostgreSQL and backend images with a verified database recovery plan. Image changes do not reverse SQL migrations.
Preserve release images and immutable commit tags. See [Backups](backups.md).

### Native test PostgreSQL

`nix/services/postgres.nix` takes the server of `plugin/package.nix` with every extension added through `postgres.withPackages`, and runs it. It owns only the initialization, the settings and the process. `plugin/pg_duckdb/default.nix` patches the pg_duckdb release binary that `devenv.yaml` locks for x86_64 Linux, and puts the DuckDB extensions in `lib/pg_duckdb/extensions`.

It does not compile DuckDB.
A cold Nix cache can require a PostGIS dependency build. Later starts reuse those outputs.

The package files only describe builds. The suites run on the server, not in the image build.

The service initializes a fresh cluster in the profile state directory at each start.
It binds only to localhost, uses UTC and keeps DuckDB secrets inside the disposable cluster.
The server uses the DuckDB extensions and the repository keys that `nix/extensions/duckdb/default.nix` bakes. It downloads nothing and keeps the signature checks on.
The fixtures exercise actual extension installation through the production migrations.
PostgreSQL needs no container runtime.

### ARM

CI builds amd64 only. The plugin has no arm64 evidence yet. Add an arm64 job with its own build, tests and artifact before an arm64 image ships.

## Related pages

[Serving](serving.md), [Pushdown](pushdown.md), [Backend registry](backends.md), [Tests](tests.md), [Images](images.md)

[^clang-format]: <https://clang.llvm.org/docs/ClangFormat.html>
[^clang-tidy]: <https://clang.llvm.org/extra/clang-tidy/>
[^cosign]: <https://docs.sigstore.dev/cosign/>
[^cppcheck]: <https://cppcheck.sourceforge.io/>
[^crane]: <https://github.com/google/go-containerregistry/blob/main/cmd/crane/README.md>
[^devenv]: <https://devenv.sh/>
[^hurl]: <https://hurl.dev/>
[^nushell]: <https://www.nushell.sh/>
[^pg-isolation-regress]: <https://github.com/postgres/postgres/tree/master/src/test/isolation>
[^pg-regress]: <https://www.postgresql.org/docs/current/regress.html>
[^pgxs]: <https://www.postgresql.org/docs/current/extend-pgxs.html>
[^ubsan]: <https://clang.llvm.org/docs/UndefinedBehaviorSanitizer.html>
[^seaweedfs]: https://seaweedfs.com
