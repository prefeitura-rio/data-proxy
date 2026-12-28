# Images and build tooling

**Read this when** you change a container image, a devenv profile or the docs build.

| Job | Code |
| --- | --- |
| Image definitions | `nix/images.nix` |
| Profiles | `nix/profiles/` |
| Dependency hashes | `nix/update.nix` |
| Extensions | `nix/extensions/`, `plugin/package.nix` |

> **Watch out**
> - A dependency change needs a new hash. Run `devenv --profile ci tasks run ci:update`.


## Code map

```mermaid
{{#include ../diagrams/code-map.mmd}}
```

## Image outputs
Nix builds all seven images: PostgreSQL, the DuckDB backend, proxy, jobs, console, sync and k6[^k6]. `crane`[^crane] pushes the OCI layouts.
`nix/images.nix` assembles every image from application packages and exposes them through `outputs.images` in all profiles.
Build an image with `devenv build outputs.images.<name>`[^devenv].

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

Refresh pnpm hashes with `nix-update`[^nix-update]. For notebook export changes, set its `outputHash` to `lib.fakeHash` before rebuilding.
Run `devenv --profile console build outputs.images.console` and copy the reported export hash into `console/notebooks/package.nix`.
The notebook Parquet extension version and hash also live in `console/notebooks/package.nix`. Update `duckdbVersion` there when changing the DuckDB-WASM engine.

The sync image includes the environment that `uv2nix`[^uv2nix] builds from `sync/uv.lock`, Goose[^goose], migrations and the shared DuckDB extension bundle.
The bundle lives in `nix/extensions/duckdb/`. `uv.lock` pins the Python distributions without a separate environment hash.

Community extension URLs can change without a DuckDB version change. Before accepting a new pin, verify the upstream release metadata and DuckDB signature checks.
Run `devenv update <input>`, refresh the matching `.duckdb_extension.info` file and run the affected component checks.

`sync/` is one flat Python project. Its `pyproject.toml` has the settings of `ruff`, `pyrefly`[^pyrefly], `vulture`[^vulture] and `pytest`. `uv sync` prepares `sync/.venv`.

## Refresh dependency hashes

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

## devenv implementation
`nix/default.nix` uses `import-tree`[^import-tree] to discover profile modules in `nix/profiles/`. Keep package functions and library helpers outside that directory.

The root `devenv.yaml` imports `proxy/`, `sync/`, `console/`, `chart/`, `docs/`, `provider/` and `plugin/`. Each folder has a `devenv.nix` with the profiles of its component. Run a profile with `devenv --profile <name> <command>`, where the command is `shell`, `up`, `test` or `tasks run <task>`.
The module `nix/services/backend.nix` supplies shared database, storage, authentication and API test services to `console` and `provider`. It contains no frontend tasks or processes.

The PostgreSQL service module supplies Goose, MiniJinja[^minijinja] and `psql` to the `sync`, `console`, `provider` and `default` profiles. The docs profile supplies Vale[^vale]. Base supplies Nushell[^nushell] and SQLite. Keycloak and PostgreSQL run as native Nix processes.
Only the k3d[^k3d] development cluster and image publishing need a container runtime.

The `proxy` profile supplies LuaJIT, LuaLS[^luals], StyLua[^stylua] and Selene[^selene] itself, with the Nix Lua dependencies and the OpenResty types.

The root `devenv.lock` pins all component inputs. Keep dependency changes in that lock rather than adding component locks.

Every component uses the NixOS 26.11 stable package set from the shared `nixpkgs` input. `devenv.lock` pins its revision.
PostgREST uses the pinned upstream 16.7 static binary, so tests need no Haskell compilation.

## Task runtime
Existing tasks use `<component>:<verb>:<target>` names and `<component>:<verb>` groups. Keep caller references consistent when changing a task name. Native dependency resolution checks whether referenced tasks exist.

- Run the lint tasks by prefix, such as `devenv --profile sync tasks run sync:lint`. devenv runs only those tasks and what they need, and starts no service.
- The proxy profile configures LuaLS itself. The default profile also enables the other editor tools, including language servers and `delve`[^delve].
- Base uses `stdenvNoCC`. Nix builds the proxy C dependencies in their own derivations. Plugin selects its PostgreSQL Clang toolchain, which takes precedence in default.
- Use plain package names unless a specific output is necessary.

Main-branch and manual CI runs upload new store paths to the `data-proxy` cache on Cachix[^cachix]. Pull-request jobs only download.
To populate the cache before merging a trusted branch, run `gh workflow run ci.yaml --ref <branch>` and wait for its jobs to finish. On your machine, run `devenv gc` to delete old environments. Set `auto-optimise-store = true` in `nix.conf`, or run `nix store optimise`, to link identical files. The services of the test stack are in `nix/services/`, the helpers in `nix/lib/default.nix` and the ports, addresses and test logins in `nix/data.nix`.

The chart, sync, console, proxy and provider profiles run checks as native task prerequisites of `devenv:enterTest`. Independent linters, format checks and type checks run concurrently. A failed check blocks the test suites. These profiles do not run checks again through the Git hook runner.

Pre-commit hooks select the same tasks or task groups for the files that you change. A check never changes a file. Run the formatter explicitly when a format check fails.

`enterTest` runs suites as plain commands. Sync runs unit, database and integration suites in that order. Dependency installation and service setup remain task prerequisites. These suites are not tasks, so executing a check group never starts them.

A source check can skip unchanged inputs through local devenv task state. CI does not restore this state across runs. Artifact builds run each time. The commit check runs each time because it reads Git history. Cocogitto[^cocogitto] validates recent commit syntax without a separate commit-type check. To force cached checks, use `devenv --profile <profile> tasks run --refresh-task-cache <task>`.

## Profile modules

| Profile                                | Use                                                                                                                                                                                                                                                                                                                  |
| -------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| `default`                              | All component tooling, including the C plugin, docs and cluster scripts.                                                                                                                                                                                                                                             |
| `db`                                   | The checks of the SQL migrations: checksums, squawk[^squawk], tbls[^tbls] and the comment query. Its `devenv.nix` is in `migrations/`. The tasks that need PostgreSQL start the test server themselves, so `devenv --profile db tasks run db:lint:tbls` needs no other command.                                      |
| `sync`, `proxy`, `console`, `provider` | One component: its lint tasks, its unit task and its services, in the `devenv.nix` of its folder. `devenv --profile <component> test` runs every hook in parallel, then the component suites and stops the services. Sync runs unit, database and integration suites in that order. `devenv up` starts the services. |
| `plugin`                               | The PGXS[^pgxs] package and its C checks. The default profile also inherits this profile.                                                                                                                                                                                                                            |
| `chart`                                | Helm, `cog` and the `ci` script.                                                                                                                                                                                                                                                                                     |
| `tools`                                | `tools:lint` checks workflows, Nushell scripts, container files and recent commit syntax.                                                                                                                                                                                                                            |
| `base`                                 | The shared environment in `nix/profiles/base.nix`.                                                                                                                                                                                                                                                                   |
| `python`                               | Python 3.14 and uv in `nix/profiles/python.nix`. Extends `base`. The `sync`, `plugin`, `db`, `console` and `provider` profiles extend it.                                                                                                                                                                            |

## Documentation assets

The Mermaid scripts come from the `mdbook-mermaid` package. A task installs them in `.book/assets/`, so the preview loads nothing from the internet. devenv prints the address. The port is 18200, or the next free port when 18200 is busy.

The HCL grammar comes from the `highlightjs-terraform` flake input in `devenv.yaml`. `devenv.lock` pins its revision. Run `devenv update highlightjs-terraform` to select the newest upstream commit. `HCL_HIGHLIGHT_JS` names the script in the Nix store. The build copies it to `.book/assets/hcl-highlight.js`, so the browser loads no highlighting assets from external sites. Release builds preserve this asset across the source checkout together with the shared book configuration.

The sidebar starts with nested sections collapsed. Use the arrow beside a chapter to expand or collapse its section. The settings are in `[output.html.fold]` in `book.toml`.

## Documentation publication

The site has one folder for each chart release, such as `v3.0.1`, and the folder `latest`. A chart release replaces only its own versioned folder. The bundle contains HTML, Markdown, `SUMMARY.md` and `llms.txt`. Both publication targets preserve the other folders.

The root entry page redirects to `latest/` and provides a direct link. Its source is `.github/pages/index.html`. Publication reads that file from the workflow commit, including when the documentation bundle comes from an older release tag.

Select a documentation version through its URL, such as `/latest/` or `/v3.0.1/`, relative to the site root. Tagged documentation uses Markdown from the tag and the workflow commit's shared book configuration.

The native path filters in `docs.yaml` select documentation source and build inputs. A matching push to `main` publishes `latest`, including a push that also changes product code. Pull requests validate docs without publishing. Product CI calls `docs.yaml` only when it creates a Helm release tag, to publish that versioned folder.

The validation job builds and checks the bundle once, then uploads it as an artifact. The publishing job copies existing `gh-pages` content and replaces only the target folder with that exact artifact. It refreshes the root entry page, then publishes the complete tree with one Pages action. It runs no Nix, build or test commands.

Configure GitHub Pages to deploy from the `gh-pages` branch and its root folder `/`. The publisher uses `RELEASE_DEPLOY_KEY` because pushes with `GITHUB_TOKEN` do not trigger branch-based Pages builds. Store the key in the GitHub `release` environment. The publishing job selects that environment directly, including when product CI calls the reusable workflow. The branch contains `.nojekyll` so Pages serves the bundle without Jekyll processing.

A newer `latest` run cancels an older run for the same ref. Versioned runs use tag-specific groups without in-progress cancellation. All publishing jobs share the `docs-publish` concurrency group to serialize branch writes.

To republish `latest`, run `docs.yaml` by hand on `main` with an empty `release_tag`. Set `release_tag` to an existing Helm tag, such as `helm-v3.0.2`, to replace that versioned folder. The same publication refreshes the root entry page without deleting other versions. Start a new run after a workflow correction because old runs retain their original workflow definition.

Documentation publication does not promote the chart to production. Production promotion remains a separate operation that requires approval.

[^cachix]: <https://www.cachix.org/>
[^cocogitto]: <https://docs.cocogitto.io/>
[^crane]: <https://github.com/google/go-containerregistry/blob/main/cmd/crane/README.md>
[^delve]: <https://github.com/go-delve/delve>
[^devenv]: <https://devenv.sh/>
[^goose]: <https://github.com/pressly/goose>
[^import-tree]: <https://github.com/vic/import-tree>
[^k3d]: <https://k3d.io/>
[^k6]: <https://grafana.com/docs/k6/latest/>
[^luals]: <https://luals.github.io/>
[^nix-update]: <https://github.com/Mic92/nix-update>
[^nushell]: <https://www.nushell.sh/>
[^pgxs]: <https://www.postgresql.org/docs/current/extend-pgxs.html>
[^pyrefly]: <https://pyrefly.org/>
[^selene]: <https://github.com/Kampfkarren/selene>
[^squawk]: <https://squawkhq.com/>
[^stylua]: <https://github.com/JohnnyMorganz/StyLua>
[^tbls]: <https://github.com/k1LoW/tbls>
[^uv2nix]: <https://github.com/pyproject-nix/uv2nix>
[^vale]: <https://vale.sh/>
[^vulture]: <https://github.com/jendrikseipp/vulture>

[^minijinja]: <https://github.com/mitsuhiko/minijinja/tree/main/minijinja-cli>

## Related pages

[Development](development.md), [Production deploys](promote.md)
