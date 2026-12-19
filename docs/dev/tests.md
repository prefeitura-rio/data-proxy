# Tests

`devenv --profile <component> test` runs every hook of the component in parallel. Each hook runs one lint or format-check task. Then `enterTest` runs the component suites. Sync separates Python unit tests, database tests and cross-component integration tests. The [repository style guide](https://github.com/prefeitura-rio/data-proxy/blob/main/STYLEGUIDE.md#tests) explains test design principles.

| Component | Checks without a service | Service-backed tests |
| --- | --- | --- |
| `plugin` | Per-component C checks through the two tarball outputs | Native `pg_regress`, `pg_isolation_regress` and Hurl against PostgreSQL/PostgREST. See [plugin tests](plugin.md#build-and-test). |
| `db` | Checksums and squawk on the new migrations | tbls, the comment query and the comment-only diff of migration 40, with PostgreSQL |
| `sync` | `pytest tests/unit` | `pytest tests/database` and `pytest tests/integration`, with PostgreSQL and SeaweedFS |
| `proxy` | The Lua specs | The Hurl files, with OpenResty, Valkey and a mock PostgREST |
| `console` | Notebook HTTP server tests with `node --test`, then Vitest | The browser tests, with PostgreSQL, SeaweedFS, Keycloak, PostgREST and the console |
| `chart` | The Helm chart tests | None |
| `tools` | Lint, format and repository integrity checks only | None |

## Run the suites

```bash
devenv --profile proxy test    # one component
devenv --profile sync test
```

Run one suite at a time on one machine. The suites share `.devenv/test-state`, and two runs can pick the same port. CI runs each suite on its own runner.

devenv skips a task when none of its input files changed since the last green run, and a skipped task takes under a second. A failed run leaves no state, so the task runs again. A change in `sync/src` runs the sync suite and the console suite, because the console tests seed their data with the sync code. Use `devenv --profile <profile> tasks run --refresh-task-cache <task>` to force cached checks. Use file paths or file globs in `execIfModified`. Update the input patterns when new file types affect a check.

## The test stack

`devenv test` starts the processes and waits for their readiness checks and setup tasks. Native lint, format and type-check prerequisites must pass before `enterTest` runs the suites.

Console and provider tests share the `backend` profile. Its sequential task, `backend:setup:stack`, starts after PostgreSQL and object storage become ready. It initializes databases, storage, roles, DBOS, Goose, rules, provisioning and fixtures, in that order. PostgREST and the control worker wait for this task. The console also waits for PostgREST. A failed command stops setup before dependent services start.

| Profile | Processes |
| --- | --- |
| `plugin` | Native PostgreSQL with pg_duckdb and SeaweedFS serve DuckDB regressions and Hurl. Core tests use isolated native PostgreSQL and PostgREST. A pg_regress case checks single-server cutover and rollback. |
| `sync` | Native PostgreSQL with pg_duckdb and PostGIS, SeaweedFS |
| `proxy` | Four OpenResty instances with a mock PostgREST each, and Valkey. The proxies start one after another. Each `lx exec` uses the shared Lux installation tree. |
| `console` | The `sync` processes, native Keycloak, PostgREST, the console with its gateway, and a worker for the `control` queue |

The focused `devenv --profile plugin shell -- nu scripts/plugin.nu http core` command selects free local ports and manages its processes directly.
It needs no container runtime. The DuckDB HTTP suite uses the disposable engine and object-storage services.
Other processes ask devenv for their ports with `ports.<name>.allocate`. A port keeps its base number when it's free and moves up when it's busy. The setup passes the real number to the tests in environment variables. The base numbers live on the processes in component profiles and `nix/services/`. PostgreSQL starts empty on every run. `devenv --profile sync tasks run s3:clean:data` empties the object store.

`scripts/db.nu` prepares the database, RBAC and persistent DuckDB secrets before test connections. It clears workflows queued during initialization before tests begin. DuckDB loads persistent secrets once per backend, so setup creates them before test queries.

`nix/services/postgres.nix` fetches the pinned pg_duckdb binary and composes native PostgreSQL 18, PostGIS and both plugins.
PostgreSQL needs no container runtime. Its versioned DuckDB extension cache survives cluster resets.
Only the first start downloads the DuckDB extensions. The database itself starts empty each time.
`pg:init` preserves an already-running cluster. Stop the profile before restarting it.

`nix/services/keycloak.nix` runs the optimized nixpkgs Keycloak package with a writable home in the profile state directory.
Each stopped-profile restart creates a fresh H2 database and imports the rendered test realm.
`kc:init` preserves a running realm. The readiness probe waits for its OpenID configuration before PostgREST downloads JWKS.
The `backend`, `console` and `provider` test stacks need no container runtime.
Podman remains necessary for the k3d development cluster and image publishing.

### Plugin HTTP configuration matrix

The plugin HTTP suites use a restricted authenticator and run their read contracts twice with prepared statements both disabled and enabled.
Additional configurations check disabled features, OpenAPI privileges, transaction preferences, schema reloads, role timeouts and connection-pool exhaustion.
Each component uses its own native reference data. The DuckDB component keeps its production request hook.
The private fixture controller owns asynchronous DDL and timeout changes. It does not share the exhausted serving connection.
Hurl owns the response assertions and bounds state-observation polls. Nushell only creates fixtures, starts processes and invokes tools.
See the [HTTP configuration table](plugin.md#http-configurations-and-lifecycle-checks) for focused commands.

## Sync tests

The suite runs with `pytest-xdist` on up to four workers. Each worker clones its own database from `test_template`. Tests that need committed sessions use isolated application or catalog clones. A setup that every worker runs takes a file lock (`one_worker_at_a_time` in `sync/tests/helpers/core.py`). A new test uses only its own schema, so it runs on any worker.

- **Unit tests** mirror Python owners under `sync/tests/unit/`. For example, `dbos/test_workflows.py` owns workflow decisions and `views/test_mappings.py` owns view mappings. They connect to no service.
- **Database tests** live under `sync/tests/database/`. They exercise owned SQL behavior with PostgreSQL or DuckDB. Subdirectories follow SQL owners, including `routing`, `postgres`, `duckdb` and `views`. Configuration and access behavior have named owner modules. RBAC property tests use 300 examples by default (`RBAC_EXAMPLES` changes the count).
- **Integration tests** live under `sync/tests/integration/`. They exercise cross-component pipeline, catalog, storage, worker shutdown and PostgreSQL/DuckDB aggregate compatibility.

`devenv --profile sync test` runs unit, database and integration suites in that order. Run a focused case with `uv run --directory sync --frozen pytest tests/<level>/<owner>/test_<module>.py`. Database and integration cases need the relevant test services.

Put a new case in its existing owner file. Mirror Python package boundaries rather than creating a file for each feature or regression. Use classes for related functions within an owner. SQL behavior belongs with its SQL owner, not an unrelated Python wrapper. Shared fixtures and helpers stay in `tests/fixtures` and `tests/helpers`. Keep one-off setup local instead of adding universal factories.

Prefer observable results, permissions, state changes and cleanup guarantees over constructor echoes or scans of incidental names. Preserve important stored-format golden cases and real-engine comparisons. Remove a case only when it adds no distinct contract or duplicates stronger coverage.

The fixture `console_api` uses the application schema that native test setup prepares. `proxy/tests/unit/fixtures/console_config.json` remains a shared configuration contract between database tests and proxy specs. This is an intentional golden document, not an incidental implementation snapshot.

Database tests verify SQL permissions and scope. The e2e suite additionally verifies HTTP profile exposure and signed-token behavior.

## Browser and proxy tests

`devenv --profile console test` runs the notebook HTTP server tests and console unit tests before the browser suite. The server tests exercise HTTP responses, not notebook execution. Run them alone with `pnpm --dir console/notebooks test` in the console shell.

The browser suite runs the `playwright-bdd` features in `console/ui/tests/features/` against the local test stack. The header of `console/ui/playwright.config.ts` explains the projects and the tags. Set `PLAYWRIGHT_GREP` to run some scenarios.

The notebook site needs a Chromium for the export of marimo. The notebooks pin the same Playwright version as the console, so the `console` shell has the matching headless shell, and `nu console/notebooks/build.nu notebooks/query.py site` works in it. `Containerfile.console` uses the Playwright image of the same version. marimo starts Chromium without a path option, so a Chromium of your system needs a link in the folder layout that Playwright expects under `PLAYWRIGHT_BROWSERS_PATH`. Keep that link outside the repository.

Proxy checks use Selene for linting, StyLua for formatting and LuaLS for typechecking. Run their direct commands from `proxy/`, as [Development](index.md#lua-dependencies-and-types) describes.

From `proxy/` in the proxy shell, run `lx --no-luarc --lua-version jit test` for the unit specs. The Hurl files in `proxy/tests/integration/` run through `devenv --profile proxy test` against the four proxies.

## End-to-end and load tests

The k6 suites need the k3d cluster, so CI doesn't run them. Run `cluster k6 e2e` before you merge a change to a permission, a role, an access policy or a view. The headers of `k6/e2e.js` and `k6/load.js` describe the scenarios, the log events, the traffic and the gates.

| Command | Work |
| --- | --- |
| `cluster k6 e2e` | Validates the deployed release. `--build` builds fresh images first, and `--scenarios a,b` runs a subset. |
| `cluster k6 smoke` | One virtual user for 40 seconds. |
| `cluster k6 load` | Ramps to `K6_PEAK_RATE` and has it. `--capacity` widens the gates. |
