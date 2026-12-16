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
| `plugin/extensions/duckdb/src/duckdb.h` | The DuckDB library internal header. |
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

Plugin tests use native PostgreSQL regressions and Hurl requests under `plugin/tests/`.
Application cases use real migrations, RBAC, DuckLake snapshots and object storage.
Test-only C bindings expose request-based operations for pg_regress. The library exports no regclass-to-query diagnostic. The extension installs no direct backend-scan or query-text SQL endpoint.

`read_path.sql` compares DuckLake, SQL handlers and library handlers for restricted, unrestricted and denied subjects.
It also checks typed values, duplicate rows, current reads, disjoint selections, prepared plans, caller restoration and spilled cursor batches.
The library test compiles against the public header without the internal header.

## Build and test

Run the database-free checks:

```bash
devenv --profile plugin build outputs.pluginChecks
```

Run the standalone PostgreSQL SDK regressions:

```bash
devenv --profile plugin build outputs.pluginRegress
```

Run the complete plugin gate: C checks, application-backed regressions, Hurl and the native SQL rollout rehearsal. The regression stage starts disposable PostgreSQL and object-storage services.

```bash
devenv --profile plugin test
```

`scripts/plugin.nu` is one script with four commands: `prepare` builds the application fixture, `regress` runs `pg_regress`, `http` runs Hurl and `rollout` rehearses the cutover. The fixture uses minijinja for production SQL templates and native `pg_regress` for assertions. Existing migration tools prepare DBOS and application objects.

For inspection, start the plugin services in one terminal:

```bash
devenv --profile plugin up
```

Then prepare or test the disposable fixture:

```bash
devenv --profile plugin shell -- nu scripts/plugin.nu prepare
devenv --profile plugin tasks run plugin:test:runtime
```

The application fixture commands own only `pg_data_proxy_core`, `pg_data_proxy_regress` and `pg_data_proxy_catalog`. The `prepare` command retains application fixtures for inspection. The `regress` command removes all three databases after execution, including failed regressions.

Synthetic extension-lifecycle cases use the core database. Application cases use the installation from the real migrations. They never remove that installation during ordinary scan or aggregate tests.

Results and diffs remain under `$DEVENV_STATE/plugin/fixtures/results/core/` and `results/application/`. Run service-backed suites sequentially. Never direct these commands at an application or production database.

## Build hardening

Both libraries build with a stack protector, fortified libc calls, zero-filled local variables, full RELRO, immediate binding and a non-executable stack. `package.nix` lists them in `hardeningEnable`. The Makefile sets the same flags for a build outside Nix. PGXS already adds `-fvisibility=hidden`.

## Planned and estimated counts

The `rows` option supplies the public estimate. The default is 1000. Planning never reads authorized source rows.
The same SQL uses the same public estimate across subjects. Ordinary `EXPLAIN` invokes no backend.

PostgREST `count=planned` uses the count query's top-level `Plan Rows`.
With a `max-rows` cap M, `count=estimated` counts at most M + 1 rows.
It returns the exact count when the result fits within M. Above M, it returns the larger of the bounded count and the estimate.
Without a cap, estimated mode counts the complete result and returns the larger of that count and the estimate.
Use `count=exact` for an exact authorized total.

## Extension boundary

The root Makefile builds both libraries from one source tree. Each library has one internal header.
The release tarball contains both shared libraries, both control files and both extension scripts.
The container installs every shared library and extension file from that tarball.
Core-only PostgreSQL regressions run without `pg_duckdb`; the DuckDB extension has its own install/drop boundary regression.
A backend handler drop invokes the core registry dependency guard before it removes that registration.

## CI and release

A plugin change reaches production in one CI run on `main`. The run tests the plugin, releases its binary, builds the image from that release and releases the chart.

```
plugin/** change
      │
      ▼
test-plugin (amd64)
  C checks, outputs.pluginRegress, devenv --profile plugin test
  (Hurl + PostgREST, pg_regress, rollout)
      │ all green
      ▼
  build outputs.pluginTarball ─ sha256 ─ attest provenance
  GitHub Release plugin-<short sha>: pg_data_proxy-<short sha>-amd64.tar.gz + SHA256SUMS   (main only)
      │ outputs: url, sha256
      ▼
push-images (matrix, postgres row)
  Containerfile.postgres --build-arg PG_DATA_PROXY_URL=<release url> --build-arg PG_DATA_PROXY_SHA256=<sha256>
  download ─ sha256sum --check ─ install ─ CREATE EXTENSION pg_data_proxy ─ push ─ sign
      ▼
plan-chart ─ release-chart: write the image digest in chart values, bump the chart version, publish
```

`Containerfile.postgres` gets the plugin the same way it gets `pg_duckdb`: it downloads a tarball from a URL and checks a sha256. Only the values differ.

| Build | `PG_DATA_PROXY_URL` | `PG_DATA_PROXY_SHA256` |
|---|---|---|
| CI | the release of the tested commit | the sha256 of the test job |
| Local test image | the file `/plugin/pg_data_proxy.tar.gz` of the `plugin-local` build context, as a `file` URL | computed from the Nix tarball |

1. **Test.** The `test-plugin` job runs for `plugin/**`, the runner, shared helpers and the workflow. It checks the release inputs and builds `outputs.pluginChecks` and `outputs.pluginRegress`. Then it runs `devenv --profile plugin test`. That profile starts the PostgreSQL test image and runs Hurl and PostgREST, `pg_regress` and the rollout.
2. **Release.** Only after the tests pass, the job builds `outputs.pluginTarball`, a reproducible tarball of `outputs.plugin`. On `main` it attests the provenance and creates the GitHub Release `plugin-<short commit sha>` with the tarball and `SHA256SUMS`. A rerun of the same commit keeps the release and fails if the checksum differs.
3. **Image.** The `push-images` job runs on `main`, and it builds the PostgreSQL image from the release URL and the checksum of the test job. A tarball that differs from the tested one fails the build. The image compiles nothing, and the final layer runs `CREATE EXTENSION pg_data_proxy`.
4. **Chart.** `plan-chart` selects the PostgreSQL image when `plugin/src/`, `plugin/Makefile`, the control file or the SQL files change, as well as `Containerfile.postgres` and `.dockerignore`. `release-chart` writes the image digest into the chart values and bumps the chart version with `cog`.

The extension version is the SQL contract: `default_version` in `pg_data_proxy.control` and the name of `pg_data_proxy--<version>.sql`. A C-only change leaves it as it is.

### Compatibility

The library links against the PostgreSQL 18.7 headers. It loads in PostgreSQL 18.4 and later. PostgreSQL 18.0 to 18.3 fail with `undefined symbol: palloc0_mul`, because those releases do not export the symbol. A new major version needs a new build, so the CI matrix must change before the image moves to PostgreSQL 19. The library needs glibc 2.14 or later today. Debian 12 has 2.36.

### Roll back

Redeploy an older image. Each image digest holds the plugin of its commit, and the Release `plugin-<short sha>` keeps the same binary. Never delete a release or move a tag, because the image build of that commit reads its URL.

### Local test image

The test image builds the same `Containerfile.postgres`. `nix/services/postgres.nix` builds `outputs.pluginTarball` from the branch and passes its directory as the `plugin-local` build context, with a `file://` URL and the computed sha256. Tests always run against the source of the branch, and nothing needs the network or a release.

### ARM

CI builds amd64 only. The plugin has no arm64 evidence yet. Add an arm64 job with its own build, tests and artifact before an arm64 image ships.
