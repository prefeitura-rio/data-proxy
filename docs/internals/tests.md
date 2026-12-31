# Tests

**Read this when** you pick the suite for a change or debug a failing CI job.

| Job | Code |
| --- | --- |
| Sync | `sync/tests/unit/`, `sync/tests/database/`, `sync/tests/integration/` |
| Proxy | `proxy/tests/` |
| Plugin | `plugin/tests/` |
| Console | `console/ui/src/**/*.test.ts` |
| End to end and load | `k6/` |

> **Watch out**
> - The default runner stops at the first failure.
> - Fix a flaky test at its cause. Never add a retry.


Run every component with `devenv --profile default test`[^devenv]. The runner starts no services and invokes each component profile in sequence.
Each component starts and stops its own services. The runner stops at the first failure and also runs the k6[^k6] lint checks.
CI keeps one component profile per job. Use a component command below for a focused run.

`devenv --profile <component> test` runs every hook of the component in parallel. Each hook runs one lint or format-check task. Then `enterTest` runs the component suites. Sync separates Python unit tests, database tests and cross-component integration tests. The [repository style guide](https://github.com/prefeitura-rio/data-proxy/blob/main/STYLEGUIDE.md#tests) explains test design principles.

| Component | Checks without a service                                           | Service-backed tests                                                                                                                                                        |
| --------- | ------------------------------------------------------------------ | --------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `plugin`  | Per-component C checks through the two image outputs               | Native `pg_regress`[^pg-regress], `pg_isolation_regress`[^pg-isolation-regress] and Hurl[^hurl] against PostgreSQL/PostgREST. See [plugin tests](plugin.md#build-and-test). |
| `db`      | Checksums and squawk[^squawk] on the new migrations                | tbls[^tbls], the comment query and a comment-only schema comparison, with PostgreSQL                                                                                        |
| `sync`    | `pytest tests/unit`                                                | `pytest tests/database` and `pytest tests/integration`, with PostgreSQL, SeaweedFS and the BigQuery emulator                                                                |
| `proxy`   | The Lua specs inside OpenResty, with no service and no test double | None. The cluster tests cover the deployed proxy.                                                                                                                           |
| `console` | Vitest                                                             | The browser tests, with PostgreSQL, SeaweedFS, Keycloak, PostgREST and the console                                                                                          |
| `chart`   | The Helm chart tests                                               | None                                                                                                                                                                        |
| `tools`   | Lint, format and repository integrity checks only                  | None                                                                                                                                                                        |

## Run the suites

```mermaid
{{#include ../diagrams/test-chooser.mmd}}
```

```bash
devenv --profile proxy test    # one component
devenv --profile sync test
```

Run one suite at a time on one machine. The suites share `.devenv/test-state`, and two runs can pick the same port. CI runs each suite on its own runner.

devenv skips a task when none of its input files changed since the last green run, and a skipped task takes under a second. A failed run leaves no state, so the task runs again. A change in `sync/src` runs the sync suite and the console suite, because the console tests seed their data with the sync code. Use `devenv --profile <profile> tasks run --refresh-task-cache <task>` to force cached checks. Only slow checks use `execIfModified`. Use file paths or file globs there, and update the input patterns when new file types affect a check.

## CI job selection

A lightweight job uses the pinned `dorny/paths-filter` action and `.github/filters.yaml` to select the six product test jobs. Unselected jobs skip before runner allocation and Nix setup. Selected jobs run their existing devenv commands and suites. Dependency downloads retain their existing GitHub and Cachix[^cachix] caches. CI stores no custom test-result markers or fingerprints.

| Change                                                                          | Product jobs selected                         |
| ------------------------------------------------------------------------------- | --------------------------------------------- |
| Chart templates or Swagger assets                                               | Chart                                         |
| Plugin sources or the extension builders                                        | Plugin, sync and console                      |
| Sync source                                                                     | Sync and console                              |
| Sync unit tests                                                                 | Sync                                          |
| Proxy source                                                                    | Proxy                                         |
| Shared proxy fixtures                                                           | Proxy and sync                                |
| Chart configuration or job scripts                                              | Chart, sync and console                       |
| Backend setup, shared configuration fixture or shared Nushell[^nushell] helpers | Console and the independent provider workflow |
| Database migrations                                                             | Db, sync and console                          |
| Shared Nix or product CI configuration                                          | All six                                       |

The independent provider workflow also follows its backend dependencies. The Docs workflow validates every pull request. Its main-branch publication filter follows documentation, included RBAC rules and build configuration. Docs builds produce the checked bundle that publication downloads, including when a chart release requests a versioned snapshot. Publication never consumes a missing or unchecked bundle.

Pull requests use their cumulative changed-file list. Main-branch pushes use the changes since the previous push. Manual product CI dispatch runs all six suites. A new PR revision cancels its obsolete CI run, but main-branch releases continue without automatic cancellation. Release gates allow intentional test-job skips and reject failed or cancelled dependencies.

This selects work by changed paths rather than remembering earlier successful runs. A component that remains in a PR diff can run again on later PR updates. Extend the filters when a new file becomes a test dependency.

## The test stack

`devenv test` starts the processes and waits for their readiness checks and setup tasks. Native lint, format and type-check prerequisites must pass before `enterTest` runs the suites.

Console and provider tests share the `nix/services/backend.nix` module. Its sequential task, `backend:setup:stack`, starts after PostgreSQL and object storage become ready. It initializes databases, storage, roles, DBOS, Goose[^goose], rules, provisioning and fixtures, in that order. PostgREST and the control worker wait for this task. The console also waits for PostgREST. A failed command stops setup before dependent services start.

`k6/fixture.json` defines the shared test projects, schemas, tables and row rules. Backend setup imports it before provisioning. The k6 setup imports it through the API and waits for provisioning. Production deployments do not import this test fixture.

| Profile   | Processes                                                                                                                                                                                    |
| --------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `plugin`  | Native PostgreSQL with the core, every plugin and pg_duckdb, plus SeaweedFS, serve the DuckDB regressions and the one PostgREST/Hurl suite. Core regressions use isolated native PostgreSQL. |
| `sync`    | Native PostgreSQL with pg_duckdb and PostGIS, SeaweedFS and the BigQuery emulator                                                                                                            |
| `proxy`   | None. The specs start no service.                                                                                                                                                            |
| `console` | Native PostgreSQL, SeaweedFS, Keycloak, PostgREST, the console with its gateway, and a worker for the `control` queue                                                                        |

Plugin SQL suites print stage banners and individual test results. Failures print the complete regression diff before cleanup.
PostgreSQL diagnostics remain in `$DEVENV_STATE/pg/log/postgresql.log`. SeaweedFS logs remain in `$DEVENV_STATE/s3/log`.
See [Output and diagnostics](plugin.md#output-and-diagnostics) for result paths and sample output.

The focused `devenv --profile plugin shell -- nu scripts/plugin.nu postgrest` command selects free local ports and manages its PostgREST processes directly.
It needs no container runtime. It uses the disposable engine and object-storage services.

Other processes ask devenv for their ports with `ports.<name>.allocate`. A port keeps its base number when it is free and moves up when it is busy. The setup passes the real number to the tests in environment variables.

The base numbers live on the processes in component profiles and `nix/services/`. PostgreSQL starts empty on every run. `devenv --profile sync tasks run s3:clean:data` empties the object store.

`scripts/db.nu` prepares the database, RBAC and persistent DuckDB secrets before test connections. It clears workflows queued during initialization before tests begin. DuckDB loads persistent secrets once per backend, so setup creates them before test queries.

`nix/services/postgres.nix` runs the server of `plugin/package.nix` with every plugin added.
PostgreSQL needs no container runtime. It uses the DuckDB extensions that `nix/extensions/duckdb/default.nix` bakes, so no start downloads anything. The database starts empty each time.
`pg:init` preserves an already-running cluster. Stop the profile before restarting it.

`nix/services/keycloak.nix` runs the optimized nixpkgs Keycloak package with a writable home in the profile state directory.
Each stopped-profile restart creates a fresh H2 database and imports the rendered test realm.
`kc:init` preserves a running realm. The readiness probe waits for its OpenID configuration before PostgREST downloads JWKS.
The `backend`, `console` and `provider` test stacks need no container runtime.
Podman remains necessary for the k3d[^k3d] development cluster and image publishing.

### Plugin HTTP configuration matrix

The plugin HTTP suites use a restricted authenticator and run their read contracts twice with prepared statements both disabled and enabled.
Additional configurations check disabled features, OpenAPI privileges, transaction preferences, schema reloads, role timeouts and connection-pool exhaustion.

The private fixture controller owns asynchronous DDL and timeout changes. It does not share the exhausted serving connection.

Hurl owns the response assertions and bounds state-observation polls. Nushell only creates fixtures, starts processes and invokes tools.
See the [HTTP configuration table](plugin.md#http-configurations-and-lifecycle-checks) for focused commands.

## Sync tests

The suite runs with `pytest-xdist` on up to four workers. Each worker clones its own database from `test_template`. Tests that need committed sessions use isolated application or catalog clones. A setup that every worker runs takes a file lock (`one_worker_at_a_time` in `sync/tests/helpers/core.py`). A new test uses only its own schema, so it runs on any worker.

- **Unit tests** mirror Python owners under `sync/tests/unit/`. For example, `dbos/test_workflows.py` owns workflow decisions and `views/test_mappings.py` owns view mappings. They connect to no service.
- **Database tests** live under `sync/tests/database/`. They exercise owned SQL behavior with PostgreSQL or DuckDB. Subdirectories follow SQL owners, including `postgres`, `duckdb` and `views`. Configuration, access and interval validation have named owner modules. RBAC property tests use 300 examples by default (`RBAC_EXAMPLES` changes the count).
- **Integration tests** live under `sync/tests/integration/`. They exercise the BigQuery connector, cross-component pipeline, catalog, storage, worker shutdown and PostgreSQL/DuckDB aggregate compatibility.

`test_bigquery.py` uses the real Google client against `nix/services/bigquery/default.nix` over local TLS. Each case owns and removes its dataset. The fixture configures the local endpoint and bounds SDK retries. It does not fabricate API responses or require Google credentials.

`devenv --profile sync test` runs unit, database and integration suites in that order. Run a focused case with `uv run --directory sync --frozen pytest tests/<level>/<owner>/test_<module>.py`. Database and integration cases need the relevant test services.

Put a new case in its existing owner file. Mirror Python package boundaries rather than creating a file for each feature or regression. Use classes for related functions within an owner. SQL behavior belongs with its SQL owner, not an unrelated Python wrapper. Shared fixtures and helpers stay in `tests/fixtures` and `tests/helpers`. Keep one-off setup local instead of adding universal factories.

Prefer observable results, permissions, state changes and cleanup guarantees over constructor echoes or scans of incidental names. Preserve important stored-format golden cases and real-engine comparisons. Remove a case only when it adds no distinct contract or duplicates stronger coverage.

The fixture `console_api` uses the application schema that native test setup prepares. `proxy/tests/fixtures/config.json` remains a shared configuration contract between database tests and proxy specs. This is an intentional golden document, not an incidental implementation snapshot.

Database tests verify SQL permissions and scope. The e2e suite additionally verifies HTTP profile exposure and signed-token behavior.

## Identity provider fixtures

The `k3d`[^k3d] test realm configures its `idp` client with:

- the client roles `dp_api` and `dp_console`
- a _User Client Role_ mapper for `role`
- a _User Attribute_ mapper with several values for `schemas`
- the users `idp_viewer` and `idp_console` that authenticate with a password

The service-account test clients carry a fixed `role` claim.

## Browser and proxy tests

`devenv --profile console test` runs the console unit tests before the browser suite. The notebook site has no tests of its own. The browser suite covers it.

The browser suite runs the `playwright-bdd` features in `console/ui/tests/features/` against the local test stack. The header of `console/ui/playwright.config.ts` explains the projects and the tags. Set `PLAYWRIGHT_GREP` to run some scenarios.

The notebook site needs a Chromium for the export of marimo. The task `console:build:nb` sets `PLAYWRIGHT_BROWSERS_PATH` to the browsers of Nixpkgs and runs `build.nu` with the Python of Nixpkgs, the same Python as the console image.

Proxy checks use Selene[^selene] for linting, StyLua[^stylua] for formatting and LuaLS[^luals] for type checks. Run their direct commands from `proxy/`, as [Development](proxy.md#lua-dependencies-and-types) describes.

`devenv --profile proxy test` is the only entrypoint of the proxy tests. After the lint tasks, `enterTest` runs the Lua specs inside OpenResty with `resty`. The specs use the real `ngx` API, the real `resty` libraries and real shared dictionaries. They use no network, no fake store and no replaced function. `cluster k6 e2e` tests the deployed proxy, PostgREST and Valkey.

## End-to-end and load tests

The k6 suites use JavaScript with JSDoc. k6 loads the source files directly, without a transpilation or bundling step.

The k6 suites need the k3d cluster and the native host BigQuery emulator. CI does not run these suites. Run `cluster k6 e2e` before you merge a change to a permission, a role, an access policy or a view. The headers of `k6/e2e.js` and `k6/load.js` describe the scenarios, the log events, the traffic and the gates.

| Command                                                           | Work                                                                                                      |
| ----------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------- |
| `cluster k6 e2e`                                                  | Validates the deployed release. `--build` builds fresh images first, and `--scenarios a,b` runs a subset. |
| `cluster k6 smoke`                                                | One virtual user for 40 seconds.                                                                          |
| `cluster k6 load`                                                 | Runs the 33-minute load profile. `--capacity` widens the gates.                                           |
| `cluster k6 load --short --peak-rate 25 --shares bottleneck=0.1`  | Runs ten minutes at a 25-request/s target, with 10% heavy and selective traffic.                          |
| `cluster k6 load --short --peak-rate 100 --shares bottleneck=0.1` | Runs the same profile at a 100-request/s target.                                                          |

### User journeys

Start `devenv up bigquery` before `cluster up` or `cluster sync`.
Every BigQuery request uses the shared host service from `nix/services/bigquery/default.nix`. No emulator runs inside Kubernetes.
The sync worker, PostgreSQL backend and k6 client use normal Google hostnames, a generated service-account key and verified TLS.

| Journey         | Behavior                                                                                                                                                                                               |
| --------------- | ------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------ |
| `onboarding`    | Project, schema and table configuration, rules, import preview and apply, permissions, audit and file authorization.                                                                                   |
| `serving`       | Gateway queries, filters, ordering, pagination, counts, aggregates, response formats and shared serving RPCs.                                                                                          |
| `access`        | Role permissions, grants, revocation, date ranges, cache isolation and rejected tokens or scopes.                                                                                                      |
| `source_change` | Row publication, unchanged runs, new partitions and schema changes.                                                                                                                                    |
| `failure`       | A failed source refresh preserves published data while another table advances, followed by recovery.                                                                                                   |
| `operations`    | Scoped run controls, schedules, history, logs, status views and read-only resources.                                                                                                                   |
| `lifecycle`     | Provisioning, publication, cached reads and removal of data, catalog metadata and storage identities.                                                                                                  |
| `cleanup`       | Table deletion removes DuckLake data, publication state and outdated storage identities without deleting the schema. |
| `proxy`         | Concurrent read sharing, gzip, large request bodies and overload responses with `Retry-After`. Read retries, single-send writes, cached responses and retention of settings during a PostgREST outage. |

The suite also runs the `cachestore`, `standby`, `failover`, `jobs`, `metrics` and `topology` journeys. These cover cache storage, replication, recovery, backups, maintenance and deployment health.
Use `cluster k6 e2e --scenarios serving,access` to select journeys. Setup still prepares the fixture.

Checks observe results through HTTP reads, audit history and subsequent runs. Infrastructure checks also inspect Kubernetes and storage.
Console browser interactions remain in Playwright.

### Plugin and DuckLake load measurements

The load command seeds `test.datasets.load_table` with 1,000,000 rows through the host emulator in 10,000-row SQL batches.
The load setup registers this table through the configuration API and synchronizes it normally.
Teardown removes its configuration. The e2e fixtures do not register it.

Heavy and selective reads target the million-row table through PostgREST directly, without the proxy cache.
Other reads retain the gateway path and cache measurements. The report separates these groups.
Both latency gates remain active unless the command specifies `--report-only`.

The short profile ramps for one minute, maintains its target for eight minutes and reduces the load for one minute.
The generator shares the local host with the application. These measurements do not establish production capacity.

[^cachix]: <https://www.cachix.org/>
[^devenv]: <https://devenv.sh/>
[^goose]: <https://github.com/pressly/goose>
[^hurl]: <https://hurl.dev/>
[^k3d]: <https://k3d.io/>
[^k6]: <https://grafana.com/docs/k6/latest/>
[^luals]: <https://luals.github.io/>
[^nushell]: <https://www.nushell.sh/>
[^pg-isolation-regress]: <https://github.com/postgres/postgres/tree/master/src/test/isolation>
[^pg-regress]: <https://www.postgresql.org/docs/current/regress.html>
[^selene]: <https://github.com/Kampfkarren/selene>
[^squawk]: <https://squawkhq.com/>
[^stylua]: <https://github.com/JohnnyMorganz/StyLua>
[^tbls]: <https://github.com/k1LoW/tbls>

## Related pages

[Development](development.md), [Plugins](plugin.md)
