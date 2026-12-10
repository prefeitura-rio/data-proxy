# pg_data_proxy development

The plugin serves read-only foreign tables through SPI and trusted private executors.

## Test layout

All plugin tests live under `plugin/tests/`. They are native PostgreSQL regressions and Hurl requests. The plugin has no C unit test and no mock of a PostgreSQL API.

- `regress/` contains native PostgreSQL regression cases, expected output, schedules and SQL fixtures. It also holds the primary and standby rollout rehearsal. The file `plugin/tests/regress/README.md` explains how to write a test and how to read an output file.
- `postgrest/` contains Hurl requests and `setup.sql`, a local SQL fixture for PostgreSQL and PostgREST integration. The header of `setup.sql` maps each Hurl file to its fixture section. Each Hurl request has a `#` title directly above it. A pair of requests has one title for the native table and one for the foreign table.

The regressions cover the request protocol through the real planner: the encoded predicates, ordering keys and aggregates, exact int64 values, NULLs, empty arrays, escaped column names and the row estimate parser.
The C guards against NULL pointers, missing arrays and undersized buffers have no SQL entry point, because the planner builds every request from catalog data and measures its buffer first. Code review and `outputs.pluginChecks` cover them.

The regression tests exercise the exposed SQL API. They cover options, privileges, return types, predicates, arrays, ordering, prepared parameters, rescans, estimates, cancellation, spill and error recovery.

The runtime cases also use real migrations, RBAC and S3-backed DuckLake snapshots. They compare foreign-table results with native PostgreSQL tables and check execution placement through EXPLAIN.

No plugin test uses pytest or a Python test runner.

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

The library builds with a stack protector, fortified libc calls, zero-filled local variables, full RELRO, immediate binding and a non-executable stack. `package.nix` lists them in `hardeningEnable`. The Makefile sets the same flags for a build outside Nix. PGXS already adds `-fvisibility=hidden`.

## Pushed types

One table in `wire.c` (`type_rules`) states what each type may do. A new type needs one entry there, a case in `wire_type` and `wire_value`, and its operators in `predicates.c`.

| Type | Predicates | Ordering and grouping | Aggregates |
| --- | --- | --- | --- |
| `bigint` | `=`, `<>`, `<`, `<=`, `>`, `>=`, `IN`, `NOT IN`, `IS NULL`, with `smallint` and `integer` widening | yes | `count`, `sum`, `avg`, `min`, `max` |
| `boolean` | `=`, `<>`, `IN`, `NOT IN`, `IS NULL` | yes | `count` |
| `uuid` | `=`, `<>`, `IN`, `NOT IN`, `IS NULL` | yes | `count` |
| `date` | `=`, `<>`, `<`, `<=`, `>`, `>=`, `IN`, `NOT IN`, `IS NULL` | yes | `count` |
| `timestamp` | the same as `date` | yes | `count` |
| `timestamptz` | the same as `date`, with a constant or a parameter only | yes | `count` |

The request carries a `uuid` value as canonical lowercase text, and the reader rejects any other form with `22023`. PostgreSQL has no `min(uuid)` or `max(uuid)`, and DuckDB has them, so the plugin cannot push them. A range comparison on `uuid` stays local, because the matrix records no case that proves it.

A `date`, a `timestamp` and a `timestamptz` value travel as canonical text: `YYYY-MM-DD`, `YYYY-MM-DDTHH:MM:SS.ffffff`, and the same with a `Z` for `timestamptz`. PostgreSQL decodes the value in the backend, so the text never depends on `TimeZone` or `DateStyle`. A `timestamptz` request is the instant in UTC, so a literal that a zone skips or repeats becomes the instant that PostgreSQL chooses before the plugin sees it. The reader accepts only that form and raises `22023` for any other. The matrix shows that PostgreSQL and DuckDB agree in UTC, America/Sao_Paulo and America/New_York, with the New York skipped and repeated hours.

These stay local: `time`, `interval` and `timetz`, an infinite value, the mixed signatures `date` against `timestamp` and `timestamp` against `timestamptz`, and any `now()` or other stable function. A source column that keeps less than microseconds (`TIMESTAMP_S`, `TIMESTAMP_MS`, `TIMESTAMP_NS`) keeps filtering in PostgreSQL, as `predicate_type` in `mappings.py` decides.

`bytea` stays local. The same hex literal means two things: PostgreSQL reads `'\x'` as an empty value, and DuckDB rejects it as an unterminated escape. A `bytea` value has no text form that both engines accept, so the matrix records the difference and the plugin keeps the type local with the reason `type`.

## Local reasons in EXPLAIN

`EXPLAIN` prints `pg_data_proxy local reasons` for each foreign scan. The value is `none` or a list of public categories. The planner records a reason at each point where it keeps work in PostgreSQL. A reason never holds a column name, a value, a claim or a policy. `EXPLAIN` runs no reader.

| Reason | Meaning |
| --- | --- |
| `join` | The query reads more than one table. |
| `HAVING` | The query has a `HAVING` clause. |
| `query shape` | Grouping sets, a window function, a set-returning function or an outer aggregate. |
| `aggregate modifier` | `DISTINCT`, `FILTER`, `ORDER BY` or a variadic aggregate. |
| `function or operator` | A function, operator or aggregate outside the supported list. |
| `type` | A column type other than `bigint`, `boolean`, `uuid`, `date`, `timestamp` and `timestamptz`, such as `bytea` and `time`. |
| `collation` | A column, comparison or ordering key that carries a collation, such as `text`. |
| `expression` | A value or key that is not a plain column, constant or parameter. |
| `unsafe qualification` | A qualification that PostgreSQL does not allow to cross the scan. |
| `local qualification` | An aggregate query with a filter that stays in PostgreSQL. |
| `ordering key` | A sort key that the reader cannot order exactly. |
| `ordering option off` | The table sets `ordering` to `false` or leaves it unset. |
| `aggregation option off` | The table sets `aggregation` to `false` or leaves it unset. |
| `pg_data_proxy.pushdown off` | The setting `pg_data_proxy.pushdown` is `off`. |
| `table option pushdown off` | The table sets `pushdown` to `false`. |

The `reasons.sql` test checks one case for each category except `unsafe qualification`. PostgreSQL keeps a leaky qualification above a security barrier before the scan sees it, so no query reaches that line. Fallback-source restrictions live in the reader views and have no reason here.

## Identity isolation

`identity.sql` serves many callers in turn from one backend, as a transaction pooler does. The reader tags each row with the subject of the claim, so a leaked row shows at once. The test checks five cases:
- Subjects `a`, `b`, `a`, none and `b` each see only their own rows.
- After a scan that fails for one subject, the next subject sees only its own rows.
- A nested-loop rescan under a claim that changes between outer rows reads the reader again.
- One generic prepared plan returns `a` for subject `a`, then `b` for subject `b`, and an open cursor keeps its own rows.
- After `SET LOCAL` ends, the scan sees no rows, with pushdown on and off.

The plugin keeps no subject state between scans. A real pooler such as PgDog, with its own session state, is not part of this test.

## Cancellation

`nu scripts/plugin.nu cancel` starts a long DuckDB scan through the plugin in one session. A second session cancels it with `pg_cancel_backend`. The scan must end within 10 seconds with a cancel error, and a new scan must return the right row. A second case runs the same scan under `statement_timeout = 2s` and requires the scan to end soon after 2 seconds. The command needs the `pg_duckdb` service, and `enterTest` runs it. It always drops its database. DuckDB runs inside the backend, so a backend that returns to idle proves that the DuckDB work stopped. `pg_duckdb` reports a cancel that reaches DuckDB as `XX000` with `Query cancelled`, and a cancel that arrives earlier as `57014`.

`pg_terminate_backend` does not stop a scan that runs inside DuckDB. In a measurement, the backend stayed `active` with no wait event after 10 seconds, and the same happened for the DuckDB query run directly in a session without the plugin. The check does not run this case, because it fails until `pg_duckdb` changes. The cause inside `pg_duckdb` is not established. Use `pg_cancel_backend` to stop a runaway scan, then end the session. The other timeout cases are in `cleanup.sql`, `lifecycle.sql` and `aggregates.sql`.

## Timeouts

The plugin adds no row, byte or group cap. An exact count runs the full authorized query and obeys `statement_timeout`. Without that setting an exact count has no time bound. PostgREST `max-rows` limits the output page. It does not bound a count, a join or an aggregate. `counts.hurl` shows that an exact count reports the full total above the row cap.

PostgreSQL applies the settings of a role only when that role logs in. PostgREST connects as one login and then switches role with `SET LOCAL ROLE`, which applies no role setting. The HTTP fixture therefore sets `statement_timeout` on its login role. `timeouts.hurl` reads the effective value in the serving session, rejects `0`, and requires `57014` with HTTP 500 for a slow scan, a slow exact count and a slow aggregate. A final request shows that the one pooled connection works after the cancels. The regress tests cover a slow scan, a slow aggregate and a slow scan with pushdown off.

The chart sets `statement_timeout` on each request role (`create_roles.sql`). By the behavior above, that setting may not reach the serving session. Check the effective value on a real cluster, and set it on the serving login or the database if it reads `0`.

## Pushdown switches

Two switches turn every pushdown off. Both disable optimization only. The reader still runs, so the permission, policy and reader checks stay in force.

| Switch | Default | Who changes it |
| --- | --- | --- |
| `pg_data_proxy.pushdown` | `on` | A superuser. Set it with `ALTER SYSTEM`, `ALTER DATABASE` or `ALTER ROLE`, or with `SET` in a session of a superuser. |
| Table option `pushdown` | `true` | The owner of the foreign table, with `ALTER FOREIGN TABLE`. |

With either switch off, PostgreSQL keeps every predicate, the ordering and the aggregates, and `EXPLAIN` names the switch. The setting wins when both are off. The `ordering` and `aggregation` table options still decide the two features when both switches are on.

A generic prepared plan keeps the setting that it was planned with. A new `SET` of the setting affects new plans only. `ALTER FOREIGN TABLE` invalidates the plans of that table. To apply a global change to existing sessions, run `DISCARD PLANS` or reconnect.

An API role cannot weaken the switch, because `SET` needs superuser rights. Per-feature switches and the resource budgets of S35 are not part of this change.

## Engine comparison

`matrix.sql` runs the same typed query in PostgreSQL and in DuckDB through `pg_duckdb`. It compares the value and the result type. It covers what the plugin pushes today: `bigint` comparisons at the int64 limits, `IN` lists with `NULL`, `NULL` tests, `boolean` tests, ordering with `NULLS FIRST` and `NULLS LAST`, the five aggregates, and `GROUP BY` on a `boolean`.

Each case in `matrix_cases` states what it expects: `same`, or the list of `type` and `value`. A case that differs without a documented expectation fails the test. The test also checks that the harness reports the difference for `7 / 2`. The error cases run in psql, because `pg_duckdb` allows no subtransaction. The test records observations. It admits no capability.

The known differences are `sum` (`numeric` in PostgreSQL, `HUGEINT` in DuckDB), `avg` (`numeric` against `double`), integer division, and the errors. `pg_duckdb` reports every DuckDB error as `XX000`, and DuckDB returns `Infinity` for a division by zero. Text, date and collation cases wait until the plugin supports those types.

## Generated cases

`generated.sql` builds 300 queries from a fixed seed (default 20260101) and compares each result, or its SQLSTATE, with the same query over a native copy. It also tests an array of 20003 members, 200 levels of `NOT` and 200 generated `rows` option strings. It runs in both regression schedules.

This is not coverage-guided fuzzing. It reaches only the query shapes that the generator builds. To reproduce a failure, run `psql --set=seed=<n> -f plugin/tests/regress/sql/generated.sql`. Keep a failing seed as a named case in the file, with a comment that gives the seed and the defect.

The aggregate reader of the test applies the pushed predicates. The plugin sends every qualification of an eligible aggregate to the reader and does not recheck it, so a reader must apply them.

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

## PostgreSQL/PostgREST HTTP tests

Run the minimal HTTP stack:

```bash
devenv --profile plugin tasks run plugin:test:http
```

The plugin profile supplies PostgREST 16.7, Hurl and plugin-enabled PostgreSQL binaries through `PLUGIN_POSTGRES_BIN`.
The HTTP task uses those binaries directly without changing PATH or starting the application-backed services.
`scripts/plugin.nu http` creates a temporary PostgreSQL cluster, loads `postgrest/setup.sql`, starts PostgREST and executes the Hurl files.
The suite uses one fixed request role and local SQL readers. It needs no JWT, proxy, Redis, Podman, DuckDB, DuckLake or application migrations.

Hurl compares foreign-table responses with native PostgreSQL reference responses.
Cases cover filters, NULLs, JSON paths, numeric and timestamp values, ordering, pagination, CSV and single-object JSON.
Count checks cover exact, planned and estimated totals, HEAD, Range, `Content-Range` and `Preference-Applied`.
Three aggregate pages verify all 2,100 groups across the 1,000-row PostgREST cap.
`types.hurl` compares numeric, double, date, timestamp, timestamptz, text, JSONB and nested values with native PostgreSQL responses.
It includes NULLs, JSON paths, ordering and per-type filters.
`routes.hurl` requires HTTP 404 and `PGRST202` for `/rpc/agg`, `/rpc/hll` and `/rpc/rows_fn`.
The standalone HTTP suite contains 87 requests across six files, including whole-row count plans and an empty result with a public planned total.

The script stops both processes after success or failure and removes PostgreSQL data after shutdown.
Logs remain under `$DEVENV_STATE/plugin-http.*/`. Backend crashes fail the suite.
This suite tests the FDW/PostgREST boundary, not source connectors, authorization policy or proxy behavior.
The same plugin profile runs application-backed source tests before HTTP tests in the full gate. Proxy tests remain in `proxy/tests/`.

## Forced DuckDB execution

With `duckdb.force_execution` on, pg_duckdb plans the foreign table into a DuckDB scan before the FDW can reject it.
The FDW planner callback raises `0A000` when DuckDB plans the scan, and pg_duckdb reports it to the client as `XX000`.
The message is `duckdb.force_execution is not supported on pg_data_proxy foreign tables`.
Without this check, the backend ignored cancellation and termination. The root cause is not established.
Set `duckdb.force_execution` to `off` for these tables. Foreign tables already push supported work to DuckDB.
Other pg_duckdb queries keep their own forced-execution behavior.
The `duckdb` regression requires the rejection for a count, a group-by and `EXPLAIN ANALYZE`, and a working scan afterwards.

## Joins and embeds

Joins stay in PostgreSQL. The plugin offers no foreign join path and pushes no join condition into a reader.
The `joins` regression compares five join and embed shapes with authorized plain tables for the subjects `all`, `restricted`, `denied` and a missing claim. It covers NULL keys, an orphan child, a parent without children and an empty match.
It also counts reader calls with `track_functions`, so a change in rescan behavior fails the test.
`embeds.hurl` compares PostgREST embeds over foreign tables with plain references. It covers a to-many embed, a to-one embed, a NULL key, an embed filter and an inner join embed.

Foreign tables cannot declare foreign keys, so PostgREST 16.7 cannot infer a relationship. A computed relationship works instead.
It is a function that takes the parent row type and returns `SETOF` the related table. It uses `SECURITY INVOKER`, `ROWS 1` for a to-one link and `ROWS 1000` for a to-many link.
The function inlines into a correlated subquery. Each side runs its own reader and applies its own policy, so a subject sees only rows it may read on both sides.
The sync service does not generate these functions yet.

A reader runs once for each scan execution, and a rescan discards its rows. A bare nested loop therefore calls the inner reader once per outer row.
A correlated embed does the same. Hash join, merge join and a nested loop over Materialize call each reader once.
No parameterized foreign path exists, so Memoize never appears and join conditions never reach a reader.

## Aggregate pages

`aggregates.hurl` compares aggregate responses from foreign tables with plain references. A fixture with groups of distinct size holds a `true` group of five rows, a `false` group of three and a NULL group of one.
PostgREST 16.7 orders an aggregate response only by columns of the table, so the cases sort by the group key. They use NULL placement, `limit` and `offset`, and an exact count.
Plans show remote aggregation with complete groups and a local sort. A filter on the grouped table reaches the aggregate reader as a pushed predicate, and the plan reports it as complete remote input.
An offset beyond the last group returns the native `416` with `PGRST103`, and the same `Content-Range` as the reference. A filter that removes every row returns an empty array.
`count()` and `id.count()` differ by the NULL ids, and the foreign table keeps that difference.

The application regression adds a second bigint maximum row. Two rows of `9223372036854775807` sum to `18446744073709551614` and average `9223372036854775807` on the pushed and the native path.
DuckDB sums bigint into a wider integer and PostgreSQL into numeric, so neither path overflows. The test fails when the pushed sum differs.

## Scan cleanup

`cleanup.sql` covers a scan that fails after it stored spilled rows, with `work_mem` at 64 kB.
It uses a reader that raises an error after 3,000 rows, a reader that returns a value that jsonb rejects on the last row, and a reader that sleeps after its rows until `statement_timeout` cancels it.
After each failure the same backend must return the complete rows of a normal scan. A nested loop must rescan a spilled scan three times and return three complete reads. A `LIMIT` must stop early and leave the next scan complete.
A repeat test runs each failure 60 times and compares the total backend memory at the tenth and last repetition. Growth of 256 kB or more fails the test.
A scratch change that leaked 64 kB for each failed scan failed this test with a drift of about 3 MB. A scratch change that skipped the cleanup of a context that PostgreSQL frees anyway did not fail it.

## Trusted boundary regression

`boundary.sql` runs after the counterexamples. For each caller context it reads the same table through every path and compares the result with a mirror of the native reference rows.
The paths are the foreign scan, `count(*)`, `count(table.*)`, `count(id)`, `sum(id)`, a grouped count, the scan reader called directly and the aggregate reader called directly.
The contexts are the subjects `all`, `restricted` and `denied`, another project, a project wildcard, another schema, and a pinned snapshot with a forged filter header.
A role without read permission must fail on every path with SQLSTATE `42501`.

A second part runs in one transaction. It reads a count, a page, a grouped count and the direct reader, publishes a row from another backend, and repeats the reads. Both sets must match.
The next transaction must read the published row. A snapshot pinned by header must stay fixed after two publications.
The test fails if a path widens a row policy. A scratch change that made the shared `rls_where` return an empty filter failed the restricted case on the scan path.

## Counterexample regressions

The application schedule includes `counterexamples.sql` after the aggregate fixtures.
Subjects with seven, one and zero authorized rows must all receive the public estimate 1000.
The aggregate case requires all 2,100 groups through the real DuckLake aggregate callback, before PostgreSQL pagination.

Negative controls first supply a count-based estimate and a callback with a 1,000-group cap.
The assertions must reject both controls before they accept the normal implementation.
These controls simulate the defective behaviors. They do not execute a historical pre-fix plugin binary.

The full plugin gate includes all 87 HTTP requests. Run sync checks separately for changes to authorization, source routing or reconciliation.
S14 remains partial. Live k6 execution requires the matching deployed stack.
Application-backed HTTP security, source-lifecycle and restart coverage also remain open.
Existing k6 publication and source-header assertions need a separate review for the documented response-header changes.
Unused image cleanup requires explicit approval. No deployment forms part of these checks.

## SQL rollout and rollback rehearsal

```bash
devenv --profile plugin tasks run plugin:test:rollout
```

The full plugin gate runs the same command after HTTP tests. No additional profile or container runtime is necessary for this focused task.
The script creates a native primary and a physical streaming standby using `pg_basebackup`.
It archives legacy serving SQL, owners and grants before applying the real extension-install migration and replacing the view.
It verifies both query paths, standby reads while primary is offline, both restart orders and restored views after fresh backend starts.

The rollback SQL refuses dependencies without CASCADE and rolls back earlier drops in the same transaction.
It preserves ordinary application tables, unrelated foreign wrappers and nonselected schemas.
The restored archive retains owner, request-role reads and a custom grant option. Repeating removal leaves restored views alone.
The rehearsal also executes the retained legacy view template and requires PostgreSQL to reject a foreign-table target with SQLSTATE `42809`.
No extra production reconciliation guard or Python adapter is necessary.

Logs and the curated archive remain under `$DEVENV_STATE/plugin-rollout.*/`. Both servers stop and their data directories disappear after the run.
This SQL-only rehearsal does not verify CNPG, Parquet, an old container image or a failover, and it does not replace a real old container image.
See the [operator runbook](../operations/plugin-rollout.md) for the remaining staging evidence and reviewed rollback SQL.

## Installation migration

Console migration `00038_pg_data_proxy.sql` installs version 1.0.0 after the application schema already exists. It checks control-file availability and loads the library before installation.

The migration requires the expected version, private schema and migration owner. It rejects an incompatible existing installation instead of changing its ownership or deleting objects.

Request roles gain no FDW-administration or entry-point execution privileges. The migration preserves existing application schema grants and data. Repeated Up execution retains the installation.

Down uses plain `DROP EXTENSION`, never CASCADE. Dependent foreign tables or servers block rollback. Restore the serving definitions and remove those dependencies before removing the extension or downgrading the image.

The runtime fixture migrates through version 37, preserves a marker row and grants, then applies version 38 and repeats provisioning. Native regressions check ownership, privileges, owner reads, dependency refusal and the migration's own Down/Up statements. PostgreSQL 18's `extension_control_path` simulates an old image without changing container files.

Install the library image on every CNPG instance before migrations run. See the [operator sequence](../operations/duckdb.md#pg_data_proxy-installation). Standby execution and restart rehearsal remain rollout checks, not claims from the single-server test fixture.

## Executor contract

A foreign table requires `read_function`, which names a schema-qualified callback in the extension schema. The callback must have the extension owner and a fixed set-returning row type. It must use `STABLE SECURITY DEFINER` and a controlled search path.

Each scan checks the reader descriptor once, after the cursor opens and before any row is fetched. The check also runs on empty results.
The reader columns must match the non-dropped foreign table columns by position, name and type.
A reader may return `text` for a `jsonb` foreign column, because the scan converts text input. Any other type difference fails.
A reader typmod must be unset or equal to the foreign table typmod. An unset typmod lets PostgreSQL enforce the foreign table precision and length.
A scan converts each column by one of three modes, chosen once per scan.
A column copies the reader value directly when the reader and foreign table have the same type OID and typmod, and the type is not a domain. The copy detoasts long values and heap_form_tuple copies them out of SPI memory.
A column converts through text when it needs jsonb parsing, typmod coercion or a domain check, so the input function still enforces them.
Aggregate readers always convert through text.

The FDW compares no collation. Values cross as text and PostgreSQL applies the foreign column collation locally.
A mismatch fails with SQLSTATE `42804`. The message names the reader and foreign table columns, and the detail gives both types.
A reader dropped and recreated with another signature fails on the next scan, including a prepared one, because the check runs for each scan.
Aggregate readers keep their fixed `text[]` result shape.

The FDW revalidates that boundary during execution. SPI retains the caller's function execution privilege checks. The callback owns authorization, row policy, source routing and snapshot validation.

Every request carries `version`, and its value is `1`. The plugin writes it from `PROXY_PROTOCOL_VERSION_TEXT` in `wire.h`. The readers check it in `require_request_version` in `scan.sql`, which `scan_predicates`, `scan_order` and `scan_aggregate` call first. A missing, wrong or non-integer version raises `22023` with `Unsupported request version: got <value>, expected 1`. Any change to the shape of a request raises the number in both places in the same change. A reader answer carries no version, so only the reader checks. The image with the plugin and the sync that renders the readers must move together, and a mismatch fails at the first request.

Requests contain `operation: scan` and optional typed predicate and ordering arrays. The FDW binds current parameter values during execution. PostgreSQL retains all original qualifications and every column needed for local operations.

Supported predicates cover bigint comparisons, Boolean equality/inequality, NULL tests, `= ANY` and `<> ALL`. Unsupported expressions remain local. Integer values use decimal JSON strings to preserve signed int64 precision.

Ordering requires trusted table option `ordering 'true'`. The callback must guarantee one global order. Compatible bigint and Boolean keys support explicit direction and NULL placement. Unsupported keys and callbacks without opt-in retain local sorting. Fallback-capable callbacks reject ordered requests.

All row bounds, joins and unsupported aggregates remain PostgreSQL-local. The public `rows` estimate defaults to 1000. Planning never queries private cardinalities or invokes the reader.

## Planned and estimated counts

Development and tests use the upstream PostgREST 16.7 input. The chart pins the same release and its container digest. Renovate groups the input and image updates.

For a simple foreign-table count query, planning reports the public `rows` option, or 1000 by default. Sync never populates it from source statistics. Every caller can observe this public value.

Subjects with seven, one and zero authorized rows receive identical estimates and costs for the same SQL. Generic plans, changed roles and claims, snapshot headers and concurrent publication do not change them. Ordinary EXPLAIN never executes either reader.

PostgREST 16.7 uses the count query's top-level `Plan Rows` for `count=planned`. Its count query selects filtered base rows without aggregate grouping. Public aggregate shape estimates therefore do not describe HTTP group totals.

With a configured `max-rows` cap M, `count=estimated` counts at most M + 1 rows. It returns that exact count when the result fits within M. Above M, it returns the larger of the bounded count and `Plan Rows`.

For example, a cap and estimate of 1000 can report 1001 for a result of 2100 rows. A low public estimate does not make estimated counts exact. Use `count=exact` for an exact authorized total.

Without a cap, estimated mode counts the complete result and returns the larger of that count and `Plan Rows`. Use exact mode when an approximation is unsuitable.

The `rows` value must be complete, finite and nonnegative. PostgreSQL clamps very small estimates to at least one row. An explicit public value above the cap remains visible to all callers.

These semantics follow the pinned release's [MainTx.hs](https://github.com/PostgREST/postgrest/blob/v16.7/src/library/PostgREST/MainTx.hs), [Statements.hs](https://github.com/PostgREST/postgrest/blob/v16.7/src/library/PostgREST/Query/Statements.hs), [QueryBuilder.hs](https://github.com/PostgREST/postgrest/blob/v16.7/src/library/PostgREST/Query/QueryBuilder.hs) and [RangeQuery.hs](https://github.com/PostgREST/postgrest/blob/v16.7/src/library/PostgREST/RangeQuery.hs).

SQL regression cases verify the planner boundary. Proxy tests verify unchanged count preferences and cached count headers.
The standalone PostgREST HTTP suite verifies count modes, pagination and removed RPC routes.
Application-backed HTTP checks remain in S14. The coordinated S11/S13 cutover removes the proxy count rewrite.

## Aggregate upper paths

Aggregate pushdown requires trusted options `aggregation 'true'` and `aggregate_function 'data_proxy.agg_<digest>'`. The aggregate callback shares the scan callback's authorization, source routing and snapshot logic.

The callback accepts structured aggregate requests and returns `TABLE (result text[])`. Each array carries group keys followed by aggregate results. NULL array elements represent SQL NULLs. PostgreSQL converts the values to the planned output types.

Supported shapes use bigint or Boolean group keys. They support `count(*)`, counts of supported columns, and bigint `sum`, `avg`, `min` and `max`. Every input predicate must have exact remote semantics.

PostgREST's `count()` becomes a whole-row count, `count(table.*)`. The FDW treats a bare whole row of its base relation as `count(*)`.
An all-NULL row still counts. `count(column)` excludes NULL column values and retains its separate semantics.
Whole rows from outer joins, projected subqueries and constructed row expressions do not qualify for this normalization. Their aggregation remains PostgreSQL-local.

DuckDB returns exact integer sums and counts for averages. PostgreSQL divides them as numeric outside the DuckDB query. Empty and denied ungrouped queries retain native count-zero and aggregate-NULL behavior.

The reader returns complete groups without a maxRows cap. PostgreSQL applies final sorting, LIMIT and OFFSET after aggregation. No intermediate group truncation occurs on this path.

HAVING, DISTINCT, FILTER, aggregate-internal ordering, grouping sets, expressions, joins and unsupported types retain local aggregation. Fallback-capable callbacks reject aggregate requests.

Group estimates use public constants and type bounds only. Each Boolean key permits at most three values, including NULL. The estimate never measures authorized or unfiltered data.

S07 remains partial. Date, numeric and floating-point aggregates and merged-source aggregation remain open. Remote row bounds remain in S06.

The FDW uses a native SELECT cursor for SPI. This prevents nested DuckDB reads from following the outer EXPLAIN rewrite. It fetches bounded batches and copies rows into a query-owned, spillable tuplestore.

The image build preserves PostgreSQL extension installation, LLVM artifacts and the existing pg_duckdb dependency pin. ARM runtime execution remains unverified. No deployment follows from these checks.
