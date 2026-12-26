# Development

This section helps you configure the repository, run the checks and find your way in the code. [Tests](tests.md) says how to run each suite. [Production deploys](promote.md) says how a release reaches production. [Terraform provider](../terraform.md#develop) covers the build, the tests and the releases of the provider. The [repository style guide](https://github.com/prefeitura-rio/data-proxy/blob/main/STYLEGUIDE.md) explains engineering principles and tradeoffs.

## Code map

```mermaid
{{#include ../diagrams/code-map.mmd}}
```

## Create the local cluster

Install Podman and enable its Docker-compatible socket. The default devenv profile supplies the cluster tools.

Start the host emulator in one terminal:

```bash
devenv up bigquery
```

Create the cluster from another terminal:

```bash
devenv shell
cluster up
cluster k6 e2e
```

`cluster up` checks the emulator before Helmfile. No Google login, service-account key or separate seed command is necessary.
The emulator reads `sync/config/seed.toml` and serves `test.datasets.*` over TLS.

A TCP relay outside Kubernetes connects the Podman network to the native host process. The relay does not terminate TLS.
CoreDNS routes the normal BigQuery, Storage Read and OAuth hostnames to that endpoint.

Local Secrets contain dummy ADC and the emulator CA bundle. Production credential configuration remains unchanged.

The command writes the cluster configuration to ignored `k3d/.kubeconfig` without changing your default kubeconfig.
It installs KEDA, k6, Istio, SeaweedFS, Keycloak, PostgreSQL, Valkey, PostgREST and Data Proxy.
Nix fetches checksum-pinned Istio charts from the matching GitHub release. Istio images use the public Docker Hub mirror.

| Command                | Work                                                                                      |
| ---------------------- | ----------------------------------------------------------------------------------------- |
| `cluster sync`         | Applies the current local image tag.                                                      |
| `cluster sync --build` | Builds and pushes new local images, then applies them.                                    |
| `cluster down`         | Stops the cluster. Run `cluster down` and `cluster up` again when the Helm install fails. |
| `cluster`              | Lists every command.                                                                      |

Nix builds all seven images: PostgreSQL, the DuckDB backend, proxy, jobs, console, sync and k6. `crane` pushes the OCI layouts.
`nix/images.nix` assembles every image from application packages and exposes them through `outputs.images` in all profiles.
Build an image with `devenv build outputs.images.<name>`.

`scripts/lib.nu` owns `IMAGES`, the published-image list for local builds, the CI push matrix and chart release pins.
Each entry supplies the profile, release and local tag prefixes, change pattern and chart image pattern.
Image names and release variable names derive from the image ID. PostgreSQL uses `18-` for release tags and `18.0.0-` for local tags.

The shared builder in `nix/lib/image.nix` includes `busybox` for debugging. The registry and node runtime must support zstd-compressed OCI layers.

| Output | Artifact | Profiles |
| --- | --- | --- |
| `outputs.images` | Seven OCI layouts: `postgres`, `pg_data_proxy_duckdb`, `proxy`, `jobs`, `console`, `sync` and `k6` | All profiles |
| `outputs.chart` | Packaged Helm chart | `chart`, `ci` and `default` |
| `outputs.provider` | Provider ZIP archives for five platforms and their checksum manifest | `provider` and `default` |

Application package files expose only the derivations their callers need. Notebook development tools remain metadata on the notebook derivation.
The notebook export stays private to its build. Native plugin tests use the package definitions without separate devenv build outputs.

The k6 image uses the Go module in `k6/runner/`. `k6/package.nix` pins its dependencies with `vendorHash`.
Update `go.mod` and run `go mod tidy` in that folder when changing dependencies.
Use the [hash refresh commands](#refresh-dependency-hashes) after a dependency change.

The console image includes the SvelteKit app and notebook site. Their pnpm dependency hashes live in `console/ui/package.nix` and `console/notebooks/package.nix`.
The notebook package also pins the marimo export output. This fixed-output build downloads Pyodide through Chromium.
It uses Nixpkgs Python with `marimo`, `polars` and `playwright`.

Refresh pnpm hashes with `nix-update`. For notebook export changes, set its `outputHash` to `lib.fakeHash` before rebuilding.
Run `devenv --profile console build outputs.images.console` and copy the reported export hash into `console/notebooks/package.nix`.
The notebook Parquet extension version and hash also live in `console/notebooks/package.nix`. Update `duckdbVersion` there when changing the DuckDB-WASM engine.

The sync image includes the environment that `uv2nix` builds from `sync/uv.lock`, Goose, migrations and the shared DuckDB extension bundle.
The bundle lives in `nix/extensions/duckdb/`. `uv.lock` pins the Python distributions without a separate environment hash.

`sync/` is one flat Python project. Its `pyproject.toml` has the settings of `ruff`, `pyrefly`, `vulture` and `pytest`. `uv sync` prepares `sync/.venv`.

## Update dependencies

Run the manual update task from the repository root:

```bash
devenv --profile ci tasks run ci:update
```

The task refreshes Nix inputs, Python and Node lockfiles, Go modules and the four application dependency hashes, in that order.
Lua libraries follow the Nix inputs. The task respects declared version constraints and the Python and Node release-age limits.

Fixed source URLs and exact version pins remain unchanged. Update those declarations explicitly when selecting a new version.

The task uses the tools in the current CI profile. Review staged and unstaged changes, then run the affected suites before committing.
It creates no commit, push or pull request.

### Refresh dependency hashes

`nix/update.nix` exposes the provider, k6 runner, console UI and notebook site to [nix-update](https://github.com/Mic92/nix-update).
It reads the root `devenv.lock` and reuses the package definitions, including the console's pnpm selection.
Run these commands from the repository root after a language lockfile change:

```bash
devenv --profile tools shell -- nix-update -f nix/update.nix provider --version=skip --no-src
devenv --profile tools shell -- nix-update -f nix/update.nix k6 --version=skip --no-src
devenv --profile tools shell -- nix-update -f nix/update.nix console.ui --version=skip --no-src
devenv --profile tools shell -- nix-update -f nix/update.nix console.notebooks --version=skip --no-src
```

These commands refresh `vendorHash` and `pnpmDeps` hashes without changing dependency versions. Review both staged and unstaged changes after the refresh.
Nix verifies aggregate dependency outputs against these hashes. Language lockfiles do not replace that verification.

The update task does not refresh the notebook export `outputHash`, the notebook Parquet extension hash or the Istio archive hash.
Refresh those hashes with their owning package or version changes. Run the affected component checks and image builds after any refresh.

## How devenv sets up the repository

`nix/default.nix` uses `import-tree` to discover profile modules in `nix/profiles/`. Keep package functions and library helpers outside that directory.

The root `devenv.yaml` imports `proxy/`, `sync/`, `console/`, `chart/`, `docs/`, `provider/` and `plugin/`. Each folder has a `devenv.nix` with the profiles of its component. Run a profile with `devenv --profile <name> <command>`, where the command is `shell`, `up`, `test` or `tasks run <task>`.

| Profile                                | Use                                                                                                                                                                                                                                                                                                                  |
| -------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `default`                              | All component tooling, including the C plugin, docs and cluster scripts.                                                                                                                                                                                                                               |
| `db` | The checks of the SQL migrations: checksums, squawk, tbls and the comment query. Its `devenv.nix` is in `migrations/`. The tasks that need PostgreSQL start the test server themselves, so `devenv --profile db tasks run db:lint:tbls` needs no other command. |
| `sync`, `proxy`, `console`, `provider` | One component: its lint tasks, its unit task and its services, in the `devenv.nix` of its folder. `devenv --profile <component> test` runs every hook in parallel, then the component suites and stops the services. Sync runs unit, database and integration suites in that order. `devenv up` starts the services. |
| `plugin`                               | The PGXS package and its C checks. The default profile also inherits this profile. |
| `chart`                                | Helm, `cog` and the `ci` script.                                                                                                                                                                                                                                                                                     |
| `tools`                                | `tools:lint` checks workflows, Nushell scripts, container files and recent commit syntax.                                                                                                                                                                                                       |
| `base` | The shared environment in `nix/profiles/base.nix`. |
| `python` | Python 3.14 and uv in `nix/profiles/python.nix`. Extends `base`. The `sync`, `plugin`, `db`, `console` and `provider` profiles extend it. |

The module `nix/services/backend.nix` supplies shared database, storage, authentication and API test services to `console` and `provider`. It contains no frontend tasks or processes.

The PostgreSQL service module supplies Goose, MiniJinja and `psql` to the `sync`, `console`, `provider` and `default` profiles. The docs profile supplies Vale. Base supplies Nushell and SQLite. Keycloak and PostgreSQL run as native Nix processes.
Only the k3d development cluster and image publishing need a container runtime.

The `proxy` profile supplies LuaJIT, LuaLS, StyLua and Selene itself, with the Nix Lua dependencies and the OpenResty types.

The root `devenv.lock` pins all component inputs. Keep dependency changes in that lock rather than adding component locks.

Every component uses the NixOS 26.11 stable package set from the shared `nixpkgs` input. `devenv.lock` pins its revision.
PostgREST uses the pinned upstream 16.7 static binary, so tests need no Haskell compilation.

The extension name is `pg_data_proxy`. It serves API foreign tables through registered backend handlers. See [`pg_data_proxy` development](plugin.md) for its executor contract and backend regression gate.

Nix builds each library independently. Each PGXS Makefile describes only its own extension.
`plugin/package.nix` builds PostgreSQL and the core. `plugin/extensions/duckdb/package.nix` builds the DuckDB backend.
`nix/images.nix` assembles their images and preserves their independent C checks.
`nix/lib/plugin.nix` supplies their common build, hardening and checks.

The images carry tested plugin builds rather than compiling C. See [plugin release](plugin.md#ci-and-release).

```bash
devenv --profile plugin build outputs.images.postgres outputs.images.pg_data_proxy_duckdb
```

These are the PostgreSQL image, which contains the core, and the DuckDB extension image. Every image depends on its component's five C checks.
The PostgreSQL image also depends on the C checks of the core.

Checks run on source copies and retain PostgreSQL warning exceptions with documented reasons.
Builds reject references to Nix store paths, so the libraries also load in the PostgreSQL image.
`plugin:lint:c` builds both validated images.

Git hooks and CI use the same build definitions.

The C code uses Kernighan and Ritchie style with four-space indentation and a limit of 120 columns. Only function braces occupy separate lines. For explicit formatting, run `clang-format -i` with the source filenames you want to change. The formatter reads `plugin/.clang-format`. `.clang-tidy` defines the analysis policy.

Editors need a compilation database. Write it with `devenv --profile plugin tasks run plugin:compdb`. The task records both standalone Makefile builds and cleans their objects. No check reads `plugin/compile_commands.json`, and Git ignores it.

Missing tools fail the build and nothing downloads them. Nix supplies the PostgreSQL SDK, Clang tools and Cppcheck.

The plugin profile exposes only the plugin packages and their OCI layouts. The services live in `nix/services/`, and component profiles remain in their own folders.

Existing tasks use `<component>:<verb>:<target>` names and `<component>:<verb>` groups. Keep caller references consistent when changing a task name. Native dependency resolution checks whether referenced tasks exist.

- Run the lint tasks by prefix, such as `devenv --profile sync tasks run sync:lint`. devenv runs only those tasks and what they need, and starts no service.
- The proxy profile configures LuaLS itself. The default profile also enables the other editor tools, including language servers and `delve`.
- Base uses `stdenvNoCC`. Nix builds the proxy C dependencies in their own derivations. Plugin selects its PostgreSQL Clang toolchain, which takes precedence in default.
- Use plain package names unless a specific output is necessary.

Main-branch and manual CI runs upload new store paths to the `data-proxy` cache on Cachix. Pull-request jobs only download.
To populate the cache before merging a trusted branch, run `gh workflow run ci.yaml --ref <branch>` and wait for its jobs to finish. On your machine, run `devenv gc` to delete old environments. Set `auto-optimise-store = true` in `nix.conf`, or run `nix store optimise`, to link identical files. The services of the test stack are in `nix/services/`, the helpers in `nix/lib/default.nix` and the ports, addresses and test logins in `nix/data.nix`.

The chart, sync, console, proxy and provider profiles run checks as native task prerequisites of `devenv:enterTest`. Independent linters, format checks and type checks run concurrently. A failed check blocks the test suites. These profiles do not run checks again through the Git hook runner.

Pre-commit hooks select the same tasks or task groups for the files that you change. A check never changes a file. Run the formatter explicitly when a format check fails.

`enterTest` runs suites as plain commands. Sync runs unit, database and integration suites in that order. Dependency installation and service setup remain task prerequisites. These suites are not tasks, so executing a check group never starts them.

A source check can skip unchanged inputs through local devenv task state. CI does not restore this state across runs. Artifact builds run each time. The commit check runs each time because it reads Git history. Cocogitto validates recent commit syntax without a separate commit-type check. To force cached checks, use `devenv --profile <profile> tasks run --refresh-task-cache <task>`.

## Run the checks

```bash
devenv --profile sync test
devenv --profile plugin test
devenv --profile proxy test
devenv --profile console test
devenv --profile provider test
devenv --profile db test
devenv --profile chart test
devenv --profile docs tasks run docs:lint
devenv --profile tools test
```

Product CI selects the chart, console, db, plugin, proxy and sync jobs with `.github/filters.yaml` before Nix setup. Each selected job runs `devenv --profile <name> test`. On main, a second matrix pushes the validated Nix images. CI calls `docs.yaml` after a chart release. The docs workflow owns its checks and publication. The provider has a separate check and release cycle.

Every pull request starts the lightweight CI selector. Unrelated product test jobs skip. Shared Nix changes select all affected checks.
The Docs workflow validates every pull request. The Provider workflow selects provider and shared backend changes.

Tools checks run through pre-commit hooks. See [provider checks](../terraform.md#automated-checks) and [docs publication](#publish-the-docs).

| Task                                                                                                                           | Checks                                                                                                                                           |
| ------------------------------------------------------------------------------------------------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------ |
| `sync:lint:ruff`, `sync:lint:types`, `sync:lint:unused`, `sync:lint:sql`, `sync:lint:fmt`                                      | Python and SQL: `ruff`, `pyrefly`, `vulture`, `sqlfluff`, `goose validate` and `ruff format --check`.                                            |
| `proxy:lint:lua`, `proxy:lint:types`, `proxy:lint:fmt`                                                                         | Lua: Selene, LuaLS type checks and `stylua --check`.                                                                                            |
| `console:lint:ui-code`, `console:lint:ui-types`, `console:lint:ui-fmt`, `console:lint:nb-code`, `console:lint:nb-types`, `console:lint:nb-fmt` | The app and the notebooks: `svelte-check --tsgo`, Oxlint, ESLint for `.svelte` files and `oxfmt --check`.                                        |
| `k6:lint:code`, `k6:lint:fmt` | The k6 suites: Oxlint and `oxfmt --check`. They run the tools of `console/ui`. |
| `chart:lint:templates`                                                                                                         | The chart.                                                                                                                                       |
| `tools:lint:wf`, `tools:lint:nu`, `tools:lint:commits`                                                       | Workflows, Nushell scripts and recent commit syntax, with `cog check`.                                                          |
| `provider:lint:go`, `provider:lint:release`                                                                                    | The provider: lint, type and formatting checks through `golangci-lint run`, and the Nix build of five release archives.                                    |
| `docs:lint:prose`, `docs:lint:references`, `docs:lint:book`                                                                                            | Vale enforces the prose rules. Reference checks validate paths, tasks, chart values and migration names. mdBook and Lychee validate the book and links. |

The chart suite validates rendered resources with pinned Kubernetes and CRD schemas from the Nix store. The test command uses unreachable HTTP proxies to detect accidental schema downloads. Schema validation uses no network access. Refresh the schema inputs with:

```bash
devenv update kubernetes-schemas
devenv update crd-schemas
```

Each profile also has a group task, such as `proxy:lint`, that runs its checks before `enterTest`. One git hook per profile runs that group. `utils.mkChecks` in `nix/lib/default.nix` declares the checks, the group and the hook from one table.

The git hooks run when you commit. They only check and never change a file, so fix the file by hand and commit again. `ripsecrets` blocks a secret. The docs task checks Markdown with Vale, while the direct Vale hook checks code comments. CI checks Markdown as `docs:lint:prose`. Run `vale <file>` in the docs shell to check a file.

### Blocking checks and advisory feedback

Compiler, type, security, resource-handling and repository-integrity failures block checks. Formatters validate consistent formatting without changing source. Diagnostic choices come from each tool configuration rather than a second style catalog.

NuLint checks Nushell syntax and runtime hazards. Errors and process failures block the check. Naming, layout and simplification suggestions remain advisory.

Pass the project configuration explicitly when running NuLint directly. NuLint does not discover it automatically:

```bash
nu-lint --config .nu-lint.toml scripts/
```

The configuration keeps runtime checks active. It disables advice that would change literal matching, discard exit-status checks or redesign established command interfaces.

Vale blocks spelling errors, contractions, semicolons and the sentence and paragraph limits in the style guide.
Other wording suggestions remain advisory. Invalid configuration and failed tools also block checks.

Book builds and link validation block publication.

Commit checks validate syntax in the recent history window and ignore merge commits.

Before a release, run the checks that CI cannot run, with a valid Google login. `cluster k6 e2e` tests the whole system. `cluster k6 load` tests the latency gates and KEDA.

## Lua dependencies and types

The proxy declares its runtime and test dependencies in `proxy/package.nix`. The root `devenv.lock` pins nixpkgs and the tableshape source input, and nixpkgs builds tableshape with `buildLuarocksPackage` from its `rockspec`. OpenResty supplies its own runtime modules, so inspect those before adding another dependency.

The shell and native OpenResty processes use the same runtime Lua libraries as the image. The unit-test environment adds Busted, Luassert and lua-cjson. The image excludes those test dependencies.

Build the proxy image with `devenv --profile proxy build outputs.images.proxy`. CI publishes it through the same image matrix as the plugins and jobs.

The environment supplies Nix-backed types through `LPEG_TYPES`, `PENLIGHT_TYPES`, `OPENRESTY_TYPES`, `BUSTED_TYPES` and `LUASSERT_TYPES`. Necessary local dependency contracts and module interfaces have adjacent `.d.lua` files. The schema registry loads definitions from `proxy/src/proxy/schemas/definitions/`. Keep matching registry declarations with those definitions.

Run each proxy check from `proxy/` inside the proxy or default devenv shell:

```bash
selene src tests
stylua --check src tests
lua-language-server --check=.
```

The root `.luarc.json` configures `.nvim.lua` and excludes component directories. A root LuaLS check does not replace the proxy check.

Use `stylua src tests` to format files. Selene owns linting, and `proxy/openresty.yaml` describes LuaJIT, OpenResty and Busted globals. LuaLS owns type checks. Its strict settings follow the environment-backed configuration in `.luarc.json`. `LLS_CHECK_LEVEL=Hint` includes every diagnostic level. `LLS_LOG_PATH` and `LLS_META_PATH` keep generated files under devenv state.

The Lua specs run inside OpenResty through `proxy/tests/run.lua`, and they start no service. Run `devenv --profile proxy test`, or run `resty tests/run.lua` from `proxy/` inside the proxy shell, with the `--shdict` options of `proxy/devenv.nix`. Nix supplies the interpreters and the dependency paths. No dependency install task runs when the shell starts.

## Script deployment boundaries

Developer commands live in `scripts/`. Helm jobs ship their own library and commands under `chart/files/scripts/`. Each command is an executable script that does one thing, and `wait.nu` groups the waits. Imports must remain inside the files available to each deployment. [SQL templates](../sql.md) describes the deployment rendering and execution contract.

## Run the console locally

```bash
devenv --profile console up
```

This also starts the notebook server, which a test run skips.

Add `-d` to run in the background, wait with `devenv processes wait` and stop with `devenv down`. Open `http://console.localhost:13001/console`, or run `devenv --profile console tasks run console:open:browser`. Sign in as `admin` (role `dp_admin`, schema `test`) with the password `admin`. The tests also use six users with the password `web-test`:

- `web_admin`: role `dp_admin`, every schema.
- `web_console`: role `dp_console`.
- `web_api`: role `dp_api`.
- `web_policy`: role `dp_policy`.
- `web_other`: role `dp_console`, schema `other`.
- `web_root`: role `dp_admin`, every schema.

No sync worker runs, so a sync run that you start stays `ENQUEUED`. A worker for the queues `control` and `schedules` runs, so cancel, resume and the schedule actions work.

## Write the docs

`devenv --profile docs up docs` serves the book with mdBook. The page order and the sidebar come from `docs/SUMMARY.md`, which you edit by hand. No script generates it.

The Mermaid scripts come from the `mdbook-mermaid` package. A task installs them in `.book/assets/`, so the preview loads nothing from the internet. devenv prints the address. The port is 18200, or the next free port when 18200 is busy.

The sidebar starts with nested sections collapsed. Use the arrow beside a chapter to expand or collapse its section. The settings are in `[output.html.fold]` in `book.toml`.

### Move a page

Update `docs/SUMMARY.md` and every link to the page. Remove the old file. Do not add redirects.

### Diagrams and exports

Each diagram has one `.mmd` source file in `docs/diagrams/`. Its owner page includes the file inside a `mermaid` fence through native mdBook inclusion. Keep the diagram name in a `%%` comment on the first line of its source.

The diagrams of [Data model](../model.md) describe the local databases. Start the console stack with `devenv --profile console up`. In another terminal, run `devenv --profile console tasks run docs:diagrams`. The task writes two `.mmd` files without starting or stopping services. The application diagram covers our tables, and the catalog diagram contains only `signer.keys`. Both diagrams omit DBOS and DuckLake internal tables.

`docs/.tbls.yaml` contains two named sections, `application` and `catalog`. Each section is a tbls configuration for its database connection. The generator passes each section to tbls through standard input. It creates no temporary configuration files. Commit the generated files after a schema change.

Run `devenv --profile docs tasks run docs:build:site` to build the complete bundle in `.book/html/`. mdBook writes HTML and Markdown, then Repomix packs the Markdown into `llms.txt`. The bundle also contains `SUMMARY.md`, the chapter Markdown and the assets. `repomix.config.json` controls the export. The preview serves the book without the Repomix export. Nothing of this goes into Git.

The book includes `migrations/rbac.json` directly in [Roles](../security/roles.md). Edit `docs/SUMMARY.md` when you add a chapter. mdBook ignores Markdown pages that you omit from that file. Verify documented commands against their current profiles and tasks.

## Publish the docs

The site has one folder for each chart release, such as `v3.0.1`, and the folder `latest`. A chart release replaces only its own versioned folder. The bundle contains HTML, Markdown, `SUMMARY.md` and `llms.txt`. Both publication targets preserve the other folders.

The root entry page redirects to `latest/` and provides a direct link. Its source is `.github/pages/index.html`. Publication reads that file from the workflow commit, including when the documentation bundle comes from an older release tag.

Select a documentation version through its URL, such as `/latest/` or `/v3.0.1/`, relative to the site root. Tagged documentation uses Markdown from the tag and the workflow commit's shared book configuration.

The native path filters in `docs.yaml` select documentation source and build inputs. A matching push to `main` publishes `latest`, including a push that also changes product code. Pull requests validate docs without publishing. Product CI calls `docs.yaml` only when it creates a Helm release tag, to publish that versioned folder.

The validation job builds and checks the bundle once, then uploads it as an artifact. The publishing job copies existing `gh-pages` content and replaces only the target folder with that exact artifact. It refreshes the root entry page, then publishes the complete tree with one Pages action. It runs no Nix, build or test commands.

Configure GitHub Pages to deploy from the `gh-pages` branch and its root folder `/`. The publisher uses `RELEASE_DEPLOY_KEY` because pushes with `GITHUB_TOKEN` do not trigger branch-based Pages builds. Store the key in the GitHub `release` environment. The publishing job selects that environment directly, including when product CI calls the reusable workflow. The branch contains `.nojekyll` so Pages serves the bundle without Jekyll processing.

A newer `latest` run cancels an older run for the same ref. Versioned runs use tag-specific groups without in-progress cancellation. All publishing jobs share the `docs-publish` concurrency group to serialize branch writes.

To republish `latest`, run `docs.yaml` by hand on `main` with an empty `release_tag`. Set `release_tag` to an existing Helm tag, such as `helm-v3.0.2`, to replace that versioned folder. The same publication refreshes the root entry page without deleting other versions. Start a new run after a workflow correction because old runs retain their original workflow definition.

Documentation publication does not promote the chart to production. Production promotion remains a separate operation that requires approval.

## Goose and the local API

Run `migrate up`, `migrate status` or `migrate down` in the console shell with `PG_DATABASE_URL` set. Use `--database ducklake` and `DUCKLAKE_ADMIN_URL` for the catalog database. [Using the API](../using.md#try-it-locally) shows how to get a token and call the local API.

Goose reads the application database files from `migrations/console/` and the catalog database files from `migrations/ducklake/`. It records applied versions in `public.goose_db_version` in each database. Its files define extensions, schemas, tables, views, functions, triggers and request-role grants.

Migrations also define runtime provisioning and worker functions. Chart scripts pass current rules, schema names and runtime values as parameters. Only role bootstrap precedes migrations.

Engine-specific secret configuration and file listing belong to the DuckDB extension.

Create a file with `goose -dir migrations/console create <name> sql`. Write its Up and Down parts, including grants for any new console table, view or function. Never edit a file that a shared database already applied.

Add a file instead. `sync:lint:sql` checks SQLFluff rules. It also runs `goose validate` on the `bootstrap`, `console` and `ducklake` directories.

`db:lint:checksums` rejects changed, missing and unlisted SQL files with `sha256sum`. `db:lint:squawk` lints the migration files that are new against `main`. Run `nu scripts/migrations.nu lint squawk --history` to count the findings of every file by rule.

The older files keep their findings, because an applied file never changes. To see what a migration changes, run `nu scripts/migrations.nu diff --version <n>` inside `devenv --profile db shell` while `devenv --profile db up` runs. Start each file with a short header that states the change and why.

Add a `COMMENT ON` for each new persistent object, in the form that [Documenting SQL](../sql.md#documenting-sql) describes. `db:lint:tbls` and `db:lint:comments` fail when a table, schema, function or procedure has no comment. They check the schemas `access`, `api`, `backends`, `config`, `data_proxy`, `postgrest`, `rbac`, `rls`, `schemas` and `syncs`.

The history audit of `lint squawk --history` reports 230 findings in the files of migrations 2 to 36 and in `ducklake` migration 2. An applied file never changes, so these files keep their findings. A new file gets the strict check, and it must not copy these patterns.

| Rule | Findings | What the file does |
| --- | --- | --- |
| `prefer-robust-stmts` | 70 | Goose runs a file in one transaction, so a failed file rolls back whole. |
| `ban-set-schema`, `renaming-object`, `renaming-table` | 82 | The statement keeps the object identity and the grants. The same file updates the callers. |
| `ban-drop-function`, `ban-drop-view`, `ban-drop-column`, `ban-drop-constraint` | 48 | The statement removes an object that the same file replaces, or that no caller uses. |
| `constraint-missing-not-valid`, `require-concurrent-index-creation`, `require-concurrent-index-deletion`, `adding-foreign-key-constraint`, `adding-not-nullable-field`, `disallowed-unique-constraint` | 26 | The statement locks its table while it runs. A new file uses `NOT VALID` with `VALIDATE`, and `CONCURRENTLY` outside a transaction. |
| `prefer-bigint-over-int` | 4 | The column keeps the type of the applied schema. A new column uses `bigint`. |

The migrations use SQLFluff for layout. Keep Goose directives and function bodies readable.

`db:lint:rbac` accepts a `SELECT` or `CALL` of `rbac.install` or `rbac.apply` in the Up part of a new file. A call in a comment, a string, a function body or a Down part does not count, because the check removes them before it searches. Call the installer with a plain `SELECT` statement.

Append only the checksum of the new file after the existing checksums pass. Replace the example path with the path of the new file:

```bash
sha256sum --check --strict migrations/SHA256SUMS &&
  sha256sum "migrations/console/<version>_<name>.sql" >> migrations/SHA256SUMS
```

Goose substitutes role names between `-- +goose ENVSUB ON` and `-- +goose ENVSUB OFF`. Quote each role name and keep `$$` function bodies outside that region, because substitution also changes dollar signs. The runner sets `RBAC_RULES` to the base64 of `migrations/rbac.json`, and migration 64 passes it to `rbac.install`.

Add a migration with the same call after each change of the rules. `db:lint:rbac` requires such a migration when `rbac.json` changes. The deployment order is request roles, DBOS, Goose, then rules and schema provisioning.

See [Initialization](../operations/initialization.md).
