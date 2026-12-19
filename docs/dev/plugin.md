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

The [request schema](../request.schema.json) defines protocol 1.
A request carries `version`, `request_id`, `operation`, `table`, `columns`, `sources`, `policy` and `options`.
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

Each component owns its pg_regress schedules, SQL files, expected output and PostgREST/Hurl files:

```text
plugin/tests/
  core/
    regress/       SDK, SQL/library handlers, publication and rollout
    isolation/     concurrent identities, cancellation, timeouts and DDL locks
    postgrest/     native SQL backend HTTP contracts
  duckdb/
    regress/       real DuckDB reads, DuckLake, policy and RPCs
    isolation/     real engine cancellation and timeout forwarding
    postgrest/     DuckLake HTTP reads, filters, aggregates and authorization
  shared/
    fixtures/      SDK metadata and fixture authentication
    lib/           public-ABI test backend
    postgrest/     portable native-twin HTTP contracts and SQL JWT signing
```

Place a test in the DuckDB stack when execution requires the DuckDB handler or engine.
Place engine-independent behavior in core. Share only fixtures that both stacks use.

Core tests start native PostgreSQL with only the core extension installed.
The SDK schedule runs without platform migrations. Core platform cases use production migrations 2 through 61.
Their native bootstrap replaces only migration 1, which installs engine dependencies that the core does not need.
The DuckDB stack tests the complete production migration chain, including migration 1 and backend installation in migration 62.

The DuckDB HTTP suite compares actual foreign-table results with native twin tables under production authorization.
The library test compiles against the public header, not either internal header.

### Test tools and coverage

Only PostgreSQL regression tools and PostgREST/Hurl contain test assertions. Nushell prepares fixtures and runs those tools.
Both stacks run the shared HTTP cases against their own foreign tables and native twins.
Core retains its type-specific HTTP cases. The shared cases add portable filters, paging, computed relationships, profiles, JWT failures and error translation.
PostgreSQL's pgcrypto signs disposable JWTs. The test stack needs no Python JWT helper.

The core SQL cases compare windows, CTEs, set operations, inheritance, transactions and additional types against native tables.
Maintenance cases check ANALYZE, VACUUM, COPY, TABLESAMPLE and unsupported schema import.
The rollout regression applies migration 38 and restores views, rows, owners and grant options on one server.
It checks dependency refusal, atomic rollback, unrelated objects and repeated removal. It does not test replication or failover.

PostgreSQL bundles postgres_fdw. Loopback connections test separate identities, cursor batches, rescans, remote EXPLAIN and reconnects.
Its planner is not an oracle for our planner. It supports writes and remote joins that our read-only wrapper does not offer.
Native tables remain the result oracle.

The isolation specifications coordinate independent sessions through locks and named steps.
Core checks cancellation, timeouts, claim isolation, repeatable-read visibility and DDL against open cursors.
The engine specification waits for a remote FETCH before cancelling the outer postgres_fdw scan.
That cancellation reaches a real DuckDB workload. A fast scan must still work afterward.
No test uses a fixed delay to guess when execution starts. PostgreSQL's isolation runner imposes the watchdog deadline.

### HTTP configurations and lifecycle checks

The fixture loader remains privileged. PostgREST connects as `http_authenticator`, a LOGIN NOINHERIT role with only the required request-role memberships.
JWTs cannot select the loader, an ungranted role or the separate controller role.
The core timeout fixture now configures the serving role, not the loader.

The HTTP runner uses one serving connection in every configuration:

| Variant | Contract |
| --- | --- |
| `default` | Component-specific and shared HTTP cases, twice against one initialized database |
| `prepared` | The same two passes with prepared statements, plus a server-side prepared-statement observation |
| `noagg` | Disabled aggregate rejection |
| `noplan` | Disabled plan output and a successful ordinary read |
| `tx` | Read requests accept explicit transaction rollback preferences |
| `txfixed` | Transaction preferences cannot override fixed commit behavior |
| `ignorepriv` | OpenAPI includes private metadata without granting table access |
| `noopenapi` | Root metadata is disabled while table reads still work |
| `lifecycle` | Publication, relationship changes, NOTIFY, timeout settings and readiness recovery, twice |
| `pool` | A controlled advisory lock exhausts the serving pool while admin health remains available |

Focused commands select one configuration:

```bash
devenv --profile plugin shell -- nu scripts/plugin.nu http core --variant prepared
devenv --profile plugin shell -- nu scripts/plugin.nu http duckdb --variant lifecycle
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

Exactly four outputs expose the two packages and their validated archives:

```bash
devenv --profile plugin build outputs.pgDataProxyCore outputs.pgDataProxyDuckDB
devenv --profile plugin build outputs.pgDataProxyCoreTarball outputs.pgDataProxyDuckDBTarball
```

Each archive depends on its component's format, compiler-warning, clang-tidy and Cppcheck results.
The core archive also depends on the native PostgreSQL SDK, SQL rollout and isolation regressions.
These checks remain internal build dependencies, not additional devenv outputs.

Run both complete test stacks:

```bash
devenv --profile plugin test
```

Run core without starting an engine or object storage:

```bash
devenv --profile plugin tasks run plugin:test:core
```

For DuckDB, start disposable services and run its stack:

```bash
devenv --profile plugin up -d
devenv --profile plugin tasks run plugin:test:duckdb
devenv --profile plugin down
```

The shared runner also accepts individual commands:

```bash
devenv --profile plugin shell -- nu scripts/plugin.nu regress core
devenv --profile plugin shell -- nu scripts/plugin.nu http core
devenv --profile plugin shell -- nu scripts/plugin.nu regress duckdb
devenv --profile plugin shell -- nu scripts/plugin.nu http duckdb
```

The DuckDB commands need the disposable services. `prepare duckdb` retains their application fixture for inspection.
Core commands create and stop native servers automatically.
DuckDB commands own `pg_data_proxy_core`, `pg_data_proxy_regress`, `pg_data_proxy_catalog` and the temporary `pg_data_proxy_isolation` database.
Regression and HTTP commands remove their fixture databases even after failures.

Core logs and diffs use `$DEVENV_STATE/plugin-core.*/`. Core HTTP logs use `$DEVENV_STATE/plugin-core-http.*/`.
DuckDB diffs use `$DEVENV_STATE/plugin/fixtures/results/`, with separate `runtime` and `application` directories.
Run service-backed suites sequentially. Never direct these commands at an application or production database.

## Build hardening

Both libraries build with a stack protector, fortified libc calls, zero-filled local variables, full RELRO, immediate binding and a non-executable stack. `nix/plugins.nix` lists them in `hardeningEnable`. The Makefile sets the same flags for a build outside Nix. PGXS already adds `-fvisibility=hidden`.

## Planned and estimated counts

The `rows` option supplies the public estimate. The default is 1000. Planning never reads authorized source rows.
The same SQL uses the same public estimate across subjects. Ordinary `EXPLAIN` invokes no backend.

PostgREST `count=planned` uses the count query's top-level `Plan Rows`.
With a `max-rows` cap M, `count=estimated` counts at most M + 1 rows.
It returns the exact count when the result fits within M. Above M, it returns the larger of the bounded count and the estimate.
Without a cap, estimated mode counts the complete result and returns the larger of that count and the estimate.
Use `count=exact` for an exact authorized total.

## Independent packages

`plugin/package.nix` builds the core. `plugin/extensions/duckdb/package.nix` builds only DuckDB and consumes the public headers.
`nix/plugins.nix` supplies their common builder, hardening, C checks and reproducible archive creation.
Each library has one internal header and its own standalone PGXS Makefile.
The root Makefile never builds an extension.

The core archive contains its library, extension files, LLVM bitcode and public header.
The DuckDB archive contains only its library, extension files and LLVM bitcode.
The PostgreSQL image installs both archives independently. It does not compile them.
The image loads both libraries. Migration 62 creates the DuckDB extension after its platform schemas and registry exist.

## CI and release

A GitHub Actions matrix builds and tests the two packages independently.
Each entry uses one command:

```bash
devenv --profile plugin build outputs.pgDataProxyCoreTarball
# The DuckDB matrix entry selects outputs.pgDataProxyDuckDBTarball.
```

The core entry runs pg_regress, pg_isolation_regress and Hurl/PostgREST without pg_duckdb.
The DuckDB entry starts native PostgreSQL and object storage, then runs pg_regress, pg_isolation_regress and Hurl/PostgREST.
Both entries upload their archive and checksum. On main, they also attest provenance.

The release job verifies both archives and publishes one immutable `plugin-<short sha>` release:

- `pg_data_proxy-<short sha>-amd64.tar.gz`
- `pg_data_proxy_duckdb-<short sha>-amd64.tar.gz`
- `SHA256SUMS`, with both checksums

A repeated release must match the existing checksums. The workflow does not replace an incompatible asset.
No packaging script duplicates Nix's archive construction.

`Containerfile.postgres` receives independent URL and checksum pairs:

| Artifact | URL argument | Checksum argument |
| --- | --- | --- |
| Core | `PG_DATA_PROXY_URL` | `PG_DATA_PROXY_SHA256` |
| DuckDB | `PG_DATA_PROXY_DUCKDB_URL` | `PG_DATA_PROXY_DUCKDB_SHA256` |

CI supplies tested release URLs. The production image keeps its pinned pgduckdb base.
Local tests use native Nix packages instead of this image.

### Compatibility

The library links against the PostgreSQL 18.7 headers. It loads in PostgreSQL 18.4 and later. PostgreSQL 18.0 to 18.3 fail with `undefined symbol: palloc0_mul`, because those releases do not export the symbol. A new major version needs a new build, so the CI matrix must change before the image moves to PostgreSQL 19. The library needs glibc 2.14 or later today. Debian 12 has 2.36.

### Roll back

Redeploy an older image. Each image digest holds the plugin of its commit, and the Release `plugin-<short sha>` keeps the same binary. Never delete a release or move a tag, because the image build of that commit reads its URL.

### Native test PostgreSQL

`nix/services/postgres.nix` composes PostgreSQL 18, PostGIS, pg_duckdb and both plugin builds through `withPackages`.
The same file fetches and patches the pinned pg_duckdb release binary. It does not compile DuckDB or build an image.
A cold Nix cache can require a PostGIS dependency build. Later starts reuse those outputs.
The package files only describe builds. `plugin/tests/default.nix` owns the test library, sandbox regression and core archive test gate.

The service initializes a fresh cluster in the profile state directory at each start.
It binds only to localhost, uses UTC and keeps DuckDB secrets inside the disposable cluster.
DuckDB extensions use a separate versioned cache. The first start downloads them. Later starts reuse them.
The fixtures exercise actual extension installation through the production migrations.
PostgreSQL needs no container runtime.

### ARM

CI builds amd64 only. The plugin has no arm64 evidence yet. Add an arm64 job with its own build, tests and artifact before an arm64 image ships.
