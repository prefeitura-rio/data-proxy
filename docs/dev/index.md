# Development

This section helps you set up the repository, run the checks and find your way in the code. [Tests](tests.md) says how to run each suite. [Production deploys](promote.md) says how a release reaches production. [Terraform provider](../terraform.md#develop) covers the build, the tests and the releases of the provider. The [repository style guide](https://github.com/prefeitura-rio/data-proxy/blob/main/STYLEGUIDE.md) explains engineering principles and tradeoffs.

## Code map

```mermaid
{{#include ../diagrams/code-map.mmd}}
```

## Set up the local cluster

Install k3d, Podman, `kubectl`, Helm and the Google Cloud CLI. The Podman network needs DNS, and the shell that runs k3d needs the Docker-compatible socket variables of Podman.

```bash
devenv --profile default shell
gcloud auth application-default login
cluster up
```

`cluster up` stops before Helmfile when the application-default credentials are missing. It writes the credentials of the cluster to the ignored `k3d/.kubeconfig` and doesn't change your kubeconfig. It installs KEDA, k6, Istio, SeaweedFS, Keycloak, PostgreSQL with `pg_duckdb`, Valkey, PostgREST and Data Proxy.

| Command                | Work                                                                                      |
| ---------------------- | ----------------------------------------------------------------------------------------- |
| `cluster sync`         | Applies the current local image tag.                                                      |
| `cluster sync --build` | Builds and pushes new local images, then applies them.                                    |
| `cluster down`         | Stops the cluster. Run `cluster down` and `cluster up` again when the Helm install fails. |
| `cluster`              | Lists every command.                                                                      |

`sync/` is one flat Python project. Its `pyproject.toml` has the settings of `ruff`, `pyrefly`, `vulture` and `pytest`. `uv sync` prepares `sync/.venv`.

## How devenv sets up the repository

The root `devenv.yaml` imports `proxy/`, `sync/`, `console/`, `chart/`, `docs/`, `provider/` and `plugin/`. Each folder has a `devenv.nix` with the profiles of its component. Run a profile with `devenv --profile <name> <command>`, where the command is `shell`, `up`, `test` or `tasks run <task>`.

| Profile                                | Use                                                                                                                                                                                                                                                                                                                  |
| -------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `default`                              | All component tooling, including the C plugin, docs and cluster scripts.                                                                                                                                                                                                                               |
| `db` | The checks of the SQL migrations: checksums, squawk, tbls and the comment query. Its `devenv.nix` is in `migrations/`. The tasks that need PostgreSQL start the test server themselves, so `devenv --profile db tasks run db:lint:tbls` needs no other command. |
| `sync`, `proxy`, `console`, `provider` | One component: its lint tasks, its unit task and its services, in the `devenv.nix` of its folder. `devenv --profile <component> test` runs every hook in parallel, then the component suites and stops the services. Sync runs unit, database and integration suites in that order. `devenv up` starts the services. |
| `plugin`                               | The xmake package and C tooling. The default profile also inherits this profile. |
| `chart`                                | Helm, `cog` and the `ci` script.                                                                                                                                                                                                                                                                                     |
| `tools`                                | `tools:lint` checks workflows, Nushell scripts, container files and recent commit syntax.                                                                                                                                                                                                       |
| `base`, `python`, `lua`                       | The parts that the other profiles share, in `nix/default.nix` and `nix/profiles/python.nix`.                                                                                                                                                                                                                         |

The `backend` profile in `nix/profiles/backend.nix` supplies shared database, storage, authentication and API test services to `console` and `provider`. It contains no frontend tasks or processes.

The PostgreSQL service module supplies Goose, MiniJinja and `psql` to the `sync`, `backend`, `console`, `provider` and `default` profiles. The docs profile supplies Vale. Base supplies Nushell, Podman and SQLite.

The `lua` profile in `nix/profiles/lua.nix` supplies LuaJIT, LuaLS, StyLua and Selene to proxy and plugin. Each component retains its runtime-specific analysis configuration. Proxy retains Lux and OpenResty types. Plugin uses a Nix stub bundle containing the pinned official xmake LuaLS addon and compatibility declarations. Each component uses separate LuaLS output directories.

The root `devenv.lock` pins all component inputs. Keep dependency changes in that lock rather than adding component locks.

The `nixpkgs-stable` input selects NixOS 26.11 for the plugin package, and its PostgreSQL SDK. Other components retain the rolling input.

The extension name is `pg_data_proxy`. It serves API foreign tables through trusted private readers. See [pg_data_proxy development](plugin.md) for its executor contract and backend regression gate.

Build the plugin package from the repository root. Its check phase runs all C checks through `xmake verify`.

```bash
devenv --profile plugin build outputs.plugin
```

For local commands, enter the environment and change to `plugin/`. The default profile supplies the same tools.

```bash
devenv --profile plugin shell
cd plugin
xmake
xmake verify
```

`xmake` builds the extension. `xmake verify` builds it and runs all C checks without changing sources.

For explicit formatting, run `clang-format -i` with the source filenames you want to change. The formatter reads `plugin/.clang-format`.

Nix supplies xmake, the PostgreSQL SDK, Clang tools and Cppcheck. The plugin uses only system dependencies and downloads no packages through xmake. `plugin/xmake.lua` declares the build targets and hooks.

`plugin/modules/` contains the Lua implementation for the PostgreSQL SDK, installation and LLVM bitcode artifacts. `xmake verify` exports `plugin/compile_commands.json` and invokes Clang tools and Cppcheck directly. It selects C sources and headers from the target definition. `.clang-format` and `.clang-tidy` define their check policies.

Missing tools cause a failure instead of an automatic download. Content hashes invalidate build artifacts after same-second source or header edits.

The plugin gate runs Lua module checks before tests. Run them directly from the repository root:

```bash
devenv --profile plugin tasks run plugin:format:lua
devenv --profile plugin tasks run plugin:lint:fmt plugin:lint:lua plugin:lint:types
```

Nix exports the read-only stub bundle as `XMAKE_TYPES`. `plugin/.luarc.json` loads it through `${env:XMAKE_TYPES}` in `workspace.library`. The bundle includes `nix/lua/xmake.d.lua`. No type declarations remain in the implementation modules. The bundle is development-only and does not enter the extension package.

Lua tool configurations live directly under `plugin/`. The commands run there and explicitly target `modules/`. They never format, lint or type-check `plugin/xmake.lua`. Module Git hooks use the same scope. LuaLS excludes the DSL and disables diagnostics for ignored files.

`xmake verify` and Nix package checks remain C-only. They do not invoke the local Lua checks.

The default profile exposes the same package output. The services live in `nix/services/`, and component profiles remain in their own folders.

Existing tasks use `<component>:<verb>:<target>` names and `<component>:<verb>` groups. Keep caller references consistent when changing a task name. Native dependency resolution checks whether referenced tasks exist.

- Run the lint tasks by prefix, such as `devenv --profile sync tasks run sync:lint`. devenv runs only those tasks and what they need, and starts no service.
- The proxy and plugin profiles inherit LuaLS from the shared Lua profile. The default profile also enables the other editor tools, including language servers and `delve`.
- Base uses `stdenvNoCC`. Proxy needs a compiler for Lux C rocks. Plugin selects its stable PostgreSQL Clang toolchain, which takes precedence in default.
- Use plain package names unless a specific output is necessary.

The CI pushes the paths that a public cache doesn't have to the cache `data-proxy` on Cachix. On your machine, run `devenv gc` to delete old environments. Set `auto-optimise-store = true` in `nix.conf`, or run `nix store optimise`, to link identical files. The services of the test stack are in `nix/services/`, the helpers in `nix/lib.nix` and the ports, addresses and test logins in `nix/data.nix`.

The chart, sync, console, proxy and provider profiles run checks as native task prerequisites of `devenv:enterTest`. Independent linters, format checks and type checks run concurrently. A failed check blocks the test suites. These profiles do not run checks again through the Git hook runner.

Pre-commit hooks select the same tasks or task groups for the files that you change. A check never changes a file. Run the formatter explicitly when a format check fails.

`enterTest` runs suites as plain commands. Sync runs unit, database and integration suites in that order. Dependency installation and service setup remain task prerequisites. These suites are not tasks, so executing a check group never starts them. The plugin runs its SDK-only unit tests through xmake.

A source check can skip unchanged inputs through local devenv task state. CI does not restore this state across runs. Artifact builds run each time. The commit check runs each time because it reads Git history. Cocogitto validates recent commit syntax without a separate commit-type check. To force cached checks, use `devenv --profile <profile> tasks run --refresh-task-cache <task>`.

## Run the checks

```bash
devenv --profile sync test
devenv --profile proxy test
devenv --profile console test
devenv --profile provider test
devenv --profile db test
devenv --profile chart test
devenv --profile docs tasks run docs:lint
devenv --profile tools test
```

Product CI runs chart, plugin, sync, proxy and console checks. The plugin job also verifies clean PostgreSQL image builds and release inputs. CI calls only `docs.yaml`, after its own jobs finish. The docs workflow owns its checks and publication. The provider has a separate check and release cycle.

Docs-only and provider-only changes use their independent workflows.
Plugin runner and shared helper changes, CI workflow changes and its release-input test also trigger product CI.
The same applies to `.dockerignore` and `renovate.json`. Other script and action paths retain their existing triggers.
The plugin job calls `tools:lint:images` explicitly. Other tools checks remain available through their profile and commit hooks. See [provider checks](../terraform.md#automated-checks) and [docs publication](#publish-the-docs).

| Task                                                               | Checks                                                                                                                                           |
| ------------------------------------------------------------------ | ------------------------------------------------------------------------------------------------------------------------------------------------ |
| `sync:lint:py`, `sync:lint:sql`, `sync:lint:fmt`                   | Python and SQL: `ruff`, `pyrefly`, `vulture`, `sqlfluff`, `goose validate` and `ruff format --check`.                                            |
| `proxy:lint:lua`, `proxy:lint:types`, `proxy:lint:fmt`             | Lua: Selene, LuaLS typechecking and `stylua --check`.                                                                                            |
| `console:lint:ui`, `console:lint:fmt`, `nb:lint:ts`, `nb:lint:fmt` | The app and the notebooks: `svelte-check --tsgo`, Oxlint, ESLint for `.svelte` files and `oxfmt --check`.                                        |
| `chart:lint:templates`, `chart:lint:toml`                               | The chart and `rbac.toml`.                                                                                                                       |
| `tools:lint:wf`, `tools:lint:ctr`, `tools:lint:nu`                 | Workflows, container files and Nushell scripts.                                                                                                  |
| `tf:lint:go`                                        | The provider: lint, type and formatting checks through `golangci-lint run`.                                                                |
| `tools:lint:commits`                                               | Recent commit syntax, with `cog check`.                                                                                                          |
| `docs:lint:prose`, `docs:lint:book`                                | Vale provides prose feedback. mdBook builds the bundle, and Lychee validates its file and heading links. A missing chapter file fails the build. |

The git hooks run when you commit. They only check and never change a file, so fix the file by hand and commit again. `ripsecrets` blocks a secret. The docs task checks Markdown with Vale, while the direct Vale hook checks code comments. CI checks Markdown as `docs:lint:prose`. Run `vale <file>` in the docs shell to check a file.

### Blocking checks and advisory feedback

Compiler, type, security, resource-handling and repository-integrity failures block checks. Formatters validate consistent formatting without changing source. Diagnostic choices come from each tool configuration rather than a second style catalog.

NuLint checks Nushell syntax and runtime hazards. Errors and process failures block the check. Naming, layout and simplification suggestions remain advisory.

Pass the project configuration explicitly when running NuLint directly. NuLint does not discover it automatically:

```bash
nu-lint --config .nu-lint.toml scripts/
```

The configuration keeps runtime checks active. It disables advice that would change literal matching, discard exit-status checks or redesign established command interfaces.

Vale wording findings remain advisory. Invalid configuration and failed tools still fail the task. Book builds and link validation remain blocking.

Commit checks validate syntax in the recent history window and ignore merge commits.

Before a release, run the checks that CI can't run, with a valid Google login. `cluster k6 e2e` tests the whole system. `cluster k6 load` tests the latency gates and KEDA.

## Lua dependencies and types

The proxy declares dependencies in `proxy/lux.toml` and pins them in `proxy/lux.lock`. Use `lx add` or `lx update` in the proxy shell for dependency changes. OpenResty already supplies its runtime modules, so inspect those before adding another dependency.

`proxy:install:rocks` runs `lx sync` before the proxy shell starts. Lux can update `proxy/lux.lock` when dependencies change. Review lock updates before committing them. The container build still rejects lock changes.

The environment supplies Nix-backed types through `LPEG_TYPES`, `PENLIGHT_TYPES`, `OPENRESTY_TYPES`, `BUSTED_TYPES` and `LUASSERT_TYPES`. Necessary local dependency contracts and module interfaces have adjacent `.d.lua` files. The schema registry loads definitions from `proxy/src/proxy/schemas/definitions/`. Keep matching registry declarations with those definitions.

Run each check directly from `proxy/` inside the proxy or default devenv shell:

```bash
selene src tests
stylua --check src tests
lua-language-server --check=.
```

Use `stylua src tests` to format files. Selene owns linting, and `proxy/openresty.yaml` describes LuaJIT, OpenResty and Busted globals. LuaLS owns typechecking. Its strict settings follow the environment-backed configuration in `.luarc.json`. `LLS_CHECK_LEVEL=Hint` includes every diagnostic level. `LLS_LOG_PATH` and `LLS_META_PATH` keep generated files under devenv state.

Lux owns package management and test execution, not formatting or linting. Managed Lux commands use `--no-luarc` to prevent generated dependency paths from replacing the type configuration. Use that flag with manual `lx add` and `lx update` commands too.

## Script deployment boundaries

Developer commands live in `scripts/`. Helm jobs ship their own library and commands under `chart/files/scripts/`. Imports must remain inside the files available to each deployment. [SQL templates](../sql.md) describes the deployment rendering and execution contract.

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

`devenv --profile docs up docs` serves the book with mdBook. The page order and the sidebar come from `docs/SUMMARY.md`, which you edit by hand. No script generates it. The Mermaid scripts come from the `mdbook-mermaid` package, so the preview loads nothing from the internet. devenv prints the address. The port is 18200, or the next free port when 18200 is busy.

The sidebar starts with nested sections collapsed. Use the arrow beside a chapter to expand or collapse its section. The settings are in `[output.html.fold]` in `book.toml`.

### Move a page

Update `docs/SUMMARY.md` and the links to the page. Add a native redirect in `book.toml` when the old address needs to keep working. For example, if `old-usage.md` moves to `using.md`, add:

```toml
[output.html.redirect]
"/old-usage.html" = "using.html"
"/old/usage.html" = "../using.html"
```

These mappings are examples, not active redirects. Each key starts with `/` and names an old path inside the book. Each destination is relative to its old page. Never prefix a destination with `/`, `latest/` or a version number. This keeps the redirect inside the current publication, under both `latest/` and version folders. Add a mapping only for a real page move.

### Diagrams and exports

Each diagram has one `.mmd` source file in `docs/diagrams/`. Its owner page includes the file inside a `mermaid` fence through native mdBook inclusion. Keep the diagram name in a `%%` comment on the first line of its source.

The diagrams of [Data model](../model.md) describe the local databases. Start the console stack with `devenv --profile console up`. In another terminal, run `devenv --profile console tasks run docs:diagrams`. The task writes two `.mmd` files without starting or stopping services. The application diagram covers our tables, and the catalog diagram contains only `signer.keys`. Both diagrams omit DBOS and DuckLake internal tables.

`docs/.tbls.yaml` contains two named sections, `application` and `catalog`. Each section is a tbls configuration for its database connection. The generator passes each section to tbls through standard input. It creates no temporary configuration files. Commit the generated files after a schema change.

Run `devenv --profile docs tasks run docs:build:site` to build the complete bundle in `.book/html/`. mdBook writes HTML and Markdown, then Repomix packs the Markdown into `llms.txt`. The bundle also contains `SUMMARY.md`, the chapter Markdown and the assets. `repomix.config.json` controls the export. The preview serves the book without the Repomix export. Nothing of this goes into Git.

The book includes `rbac.toml` directly in [Roles](../security/roles.md). Edit `docs/SUMMARY.md` when you add a chapter. mdBook ignores Markdown pages that you omit from that file. Verify documented commands against their current profiles and tasks.

## Publish the docs

The site has one folder for each chart release, such as `v3.0.1`, and the folder `latest`. A chart release replaces only its own versioned folder. The bundle contains HTML, Markdown, `SUMMARY.md` and `llms.txt`. Both publication targets preserve the other folders.

The root entry page redirects to `latest/` and provides a direct link. Its source is `.github/pages/index.html`. Publication reads that file from the workflow commit, including when the documentation bundle comes from an older release tag.

The book toolbar has a documentation version selector. It lists `latest (main)` and published versions, with the newest version first. Selecting a version opens its home page. The selector stays hidden if version metadata is unavailable.

The Nushell script `docs-versions.nu` generates `versions.json` from folders in the prepared publication tree. It filters and sorts versions before the browser reads the list. It does not list unpublished release tags. Tagged documentation uses Markdown from the tag and the workflow commit's shared book configuration and selector. Existing versions receive the selector when you republish them.

The native path filters in `docs.yaml` select documentation source and build inputs. A matching push to `main` publishes `latest`, including a push that also changes product code. Pull requests validate docs without publishing. Product CI calls `docs.yaml` only when it creates a Helm release tag, to publish that versioned folder.

The validation job builds and checks the bundle once, then uploads it as an artifact. The publishing job copies existing `gh-pages` content and replaces only the target folder with that exact artifact. It refreshes the root entry page and version metadata, then publishes the complete tree with one Pages action. It runs no Nix, build or test commands.

Configure GitHub Pages to deploy from the `gh-pages` branch and its root folder `/`. The publisher uses `RELEASE_DEPLOY_KEY` because pushes with `GITHUB_TOKEN` do not trigger branch-based Pages builds. Store the key in the GitHub `release` environment. The publishing job selects that environment directly, including when product CI calls the reusable workflow. The branch contains `.nojekyll` so Pages serves the bundle without Jekyll processing.

A newer `latest` run cancels an older run for the same ref. Versioned runs use tag-specific groups without in-progress cancellation. All publishing jobs share the `docs-publish` concurrency group to serialize branch writes.

To republish `latest`, run `docs.yaml` by hand on `main` with an empty `release_tag`. Set `release_tag` to an existing Helm tag, such as `helm-v3.0.2`, to replace that versioned folder. The same publication refreshes the root entry page without deleting other versions. Start a new run after a workflow correction because old runs retain their original workflow definition.

Documentation publication does not promote the chart to production. Production promotion remains a separate operation that requires approval.

## Goose and the local API

Run `migrate up`, `migrate status` or `migrate down` in the console shell with `PG_DATABASE_URL` set. Use `--database ducklake` and `DUCKLAKE_ADMIN_URL` for the catalog database. [Using the API](../using.md#try-it-locally) shows how to get a token and call the local API.

Goose reads the application database files from `migrations/console/` and the catalog database files from `migrations/ducklake/`. It records applied versions in `public.goose_db_version` in each database. Its files define extensions, schemas, tables, views, functions, triggers and request-role grants. Configuration that depends on credentials, `rbac.toml`, console schemas or a sync run stays in the chart and templates.

Create a file with `goose -dir migrations/console create <name> sql`. Write its Up and Down parts, including grants for any new console table, view or function. Never edit a file that a shared database already applied. Add a file instead. `sync:lint:sql` checks SQLFluff rules and `goose validate`. `db:lint:checksums` rejects changed, missing and unlisted SQL files with `sha256sum`. `db:lint:squawk` lints the migration files that are new against `main`. To see what a migration changes, run `nu scripts/migrations.nu diff --version <n>` inside `devenv --profile db shell` while `devenv --profile db up` runs. Start each file with a short header that states the change and why. Add a `COMMENT ON` for each new persistent object, in the form that [Documenting SQL](../sql.md#documenting-sql) describes. `db:lint:tbls` and `db:lint:comments` fail when a table, schema, function or procedure of the console, config, data_proxy, rbac or access schema has no comment.

Append only the checksum of the new file after the existing checksums pass. Replace the example path with the path of the new file:

```bash
sha256sum --check --strict migrations/SHA256SUMS &&
  sha256sum migrations/console/00037_example.sql >> migrations/SHA256SUMS
```

Goose substitutes role names between `-- +goose ENVSUB ON` and `-- +goose ENVSUB OFF`. Quote each role name and keep `$$` function bodies outside that region, because substitution also changes dollar signs. The deployment order is request roles, DBOS, Goose, then rules and schema provisioning. See [Initialization](../operations/initialization.md).
