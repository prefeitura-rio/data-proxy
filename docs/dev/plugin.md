# pg_data_proxy development

The plugin serves read-only foreign tables through SPI and trusted private executors.

## Test layout

All plugin tests live under `plugin/tests/`. They are native PostgreSQL regressions and Hurl requests. The plugin has no C unit test and no mock of a PostgreSQL API.

- `regress/` contains native PostgreSQL regression cases, expected output, schedules and SQL fixtures. It also holds the primary and standby rollout rehearsal.
- `postgrest/` contains Hurl requests and `setup.sql`, a local SQL fixture for PostgreSQL and PostgREST integration. The header of `setup.sql` maps each Hurl file to its fixture section. Each Hurl request has a `#` title directly above it. A pair of requests has one title for the native table and one for the foreign table.
- `profile/` holds diagnostics that stay outside the gate.

The regressions cover the request protocol through the real planner: the encoded predicates, ordering keys and aggregates, exact int64 values, NULLs, empty arrays, escaped column names and the row estimate parser.
The C guards against NULL pointers, missing arrays and undersized buffers have no SQL entry point, because the planner builds every request from catalog data and measures its buffer first. Code review and `xmake verify` cover them.

The regression tests exercise the exposed SQL API. They cover options, privileges, return types, predicates, arrays, ordering, prepared parameters, rescans, estimates, cancellation, spill and error recovery.

The runtime cases also use real migrations, RBAC and S3-backed DuckLake snapshots. They compare foreign-table results with native PostgreSQL tables and check execution placement through EXPLAIN.

No plugin test uses pytest or a Python test runner.

## Build and test

Run the database-free checks:

```bash
devenv --profile plugin shell -- bash -c 'cd plugin && xmake verify'
```

Run the standalone PostgreSQL SDK regressions:

```bash
devenv --profile plugin build outputs.pluginRegress
```

Run the complete plugin gate: C checks, application-backed regressions, Hurl and the native SQL rollout rehearsal. The regression stage starts disposable PostgreSQL and object-storage services.

```bash
devenv --profile plugin test
```

`scripts/plugin.nu` owns application fixture preparation and runtime regression execution. It uses minijinja for production SQL templates and native `pg_regress` for assertions. Existing migration tools prepare DBOS and application objects.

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

## CI and release inputs

Product CI runs the plugin gate for `plugin/**`, its runner and shared helpers, the workflow, image definitions and shared environment changes.
The plugin job checks release inputs, runs `xmake verify`, builds `outputs.pluginRegress`, then runs the full plugin gate.
A final step builds PostgreSQL with `--no-cache` from an isolated context containing only the declared image inputs.
The final image layer must install `pg_data_proxy` successfully. Image publication depends on every existing component test job, including the plugin job.

The PostgreSQL release pattern in `scripts/lib.nu` includes `Containerfile.postgres`, `.dockerignore`, `plugin/xmake.lua`, extension SQL and control files, modules and sources.
SQL regressions, HTTP cases, development profiles and documentation still trigger checks, but they do not select a PostgreSQL image release by themselves.
The image context excludes every test, fixture and `.xmake` state through `.dockerignore`.

Run the release-input checks locally:

```bash
devenv --profile tools tasks run tools:lint:images
```

The table-driven checks cover image selection and extraction of both xmake pin fields.
CI calls the same task, and `tools:lint` includes it.
The clean-context build uses the source files in the checkout, not files under `/tmp/pi/`.

### Update xmake

`Containerfile.postgres` pins a GitHub release tag, such as `v3.1.2`, and its source archive SHA-256.
Keep `XMAKE_VERSION` and `XMAKE_SHA256` adjacent. Renovate extracts both through its GitHub release attachments datasource and updates them together.
The `plugin build tools` group retains the existing approval requirement for major updates.
A mismatched checksum fails the image build before xmake compilation. Nix continues to supply the development-shell xmake package independently.

Release tag prefixes, chart approval, signing and provider release rules remain unchanged. These checks do not deploy anything.
Local clean-context verification covers amd64. ARM execution and GitHub runner results require their own evidence.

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

## Forced DuckDB execution diagnostic

```bash
devenv --profile plugin tasks run plugin:repro:forced
```

The task starts a disposable container from the plugin test image. It never touches the shared service.
It runs a grouped count over a foreign table with `duckdb.force_execution` off as a control. It then cancels a slow scan and requires SQLSTATE 57014 within two seconds, with a usable backend.
The forced query runs with `statement_timeout` of five seconds. If it stays active, the task waits 12 seconds, calls `pg_cancel_backend`, waits three seconds, then calls `pg_terminate_backend` and waits three more.
Every client and observer command has its own deadline, so the task cannot block.

The outcome is `completed`, `rejected`, `cancelled`, `terminated`, `stuck` or `harness-error`. The task exits non-zero unless the outcome is `rejected`.
`result.json` under `/tmp/pi/plugin-forced.*` holds timings, the plan, wait-event samples, both signal results and the log tail.
The task stops its container with SIGINT after a rejection. It uses SIGQUIT only after a stuck result and never uses SIGKILL.

The task now requires the outcome `rejected` within five seconds, with the FDW message and no signal.
It runs in the plugin gate after the HTTP suite. A hang or a late rejection fails the gate.

With `duckdb.force_execution` on, pg_duckdb plans the foreign table into a DuckDB scan before the FDW can reject it.
The FDW planner callback raises `0A000` when DuckDB plans the scan, and pg_duckdb reports it to the client as `XX000`.
The message is `duckdb.force_execution is not supported on pg_data_proxy foreign tables`.
Without this check, the backend ignored cancellation and termination. The root cause is not established.
A probe of the stuck backend showed every thread waiting on a futex.
Set `duckdb.force_execution` to `off` for these tables. Foreign tables already push supported work to DuckDB.
Other pg_duckdb queries keep their own forced-execution behavior.

## Scan profile diagnostic

The tasks `plugin:profile:scan`, `plugin:profile:join` and `plugin:profile:memory` run the three profile commands with their default samples. They stay out of the gate. Run one with `devenv --profile plugin tasks run plugin:profile:scan`. Pass options through the command:

```bash
devenv --profile plugin shell -- nu scripts/plugin.nu profile-scan --samples 30
```

The command profiles equivalent scan paths in a disposable container and stays outside the gate. It needs at least 20 samples per case.
Each case runs inside one backend, because the DuckDB tables belong to that backend. The order of the cases rotates for each iteration, and three warm-up iterations are discarded.
The shapes are a narrow table (`bigint`, `boolean`) and a wide table (bigint, boolean, text, numeric, timestamp, JSON text), each with 50,000 rows.
The paths are the DuckDB engine alone, the reader function, a view over the reader, and the foreign table. The command fails when the paths read different values.
A second file measures PostgreSQL text output and input per type, and the request cost of IN lists of 1 to 100,000 values.
`result.json` and `table.md` under `/tmp/pi/plugin-profile.*` hold the median, p95, minimum, maximum and standard deviation of each case.

Before the conversion change, the foreign table needed about 2.3 times the time of the view on the narrow shape, and about 2.7 times on the wide shape.
An instrumented build attributed nearly all of the extra time to text conversion: output through `SPI_getvalue` and input through `BuildTupleFromCStrings`.
SPI fetch matched the reader time. The tuplestore and the request encoding cost little.

After the change, the same 30-sample profile gives 17.0 ms against 9.5 ms for the view on the narrow shape (ratio 1.8), and 109 ms against 91 ms on the wide shape (ratio 1.2).
The wide foreign scan fell from 228 ms to 109 ms. The narrow scan fell from 20.9 ms to 17.0 ms.
The remaining wide overhead is jsonb parsing. A 1,000,000-row scan keeps the same peak backend memory, about 66 MB.
These figures describe one machine and a small fixture. They are not a production estimate.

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

`profile-join` measures this outside the gate:

```bash
devenv --profile plugin shell -- nu scripts/plugin.nu profile-join --samples 20
```

It runs a join and a correlated embed under five planner settings, with 300 parents and 10,000 children.
The results use one machine and a small fixture. They show the call pattern, not production latency.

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

```bash
devenv --profile plugin shell -- nu scripts/plugin.nu profile-memory
```

The command reads the peak resident size of a backend from `/proc` for a one-million-row scan at `work_mem` of 4 MB. It then checks a repeated scan and a cancelled scan in the same backend.
On the development machine the peak was about 21 MB, which equals the size of an idle backend that loaded DuckDB. A second scan and a cancelled scan stayed within ten and twenty percent.
The tuplestore spills to disk, so a scan of any size keeps backend memory flat. The limit is 60 MB.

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

Logs, the curated archive and `report.json` remain under `$DEVENV_STATE/plugin-rollout.*/`. Both servers stop and their data directories disappear after the run.
The report marks CNPG, Parquet, old-image and failover verification false. This SQL-only rehearsal does not replace a real old container image.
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
