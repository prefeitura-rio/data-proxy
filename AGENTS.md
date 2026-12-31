# Working in this repository

Data-proxy serves source data through PostgreSQL, DuckLake and an OpenResty proxy. Read the [style guide](STYLEGUIDE.md) for the files that you change.

## Commands

Run the checks before you finish a change. Run them inside `devenv`.

```bash
devenv --profile default test
```

The default test runs sync, plugin, proxy, console, provider, db, chart, docs and tools in sequence. It stops at the first failure.
It also runs the k6 lint checks. Each component owns its services, so the default runner starts no shared services.

This full run takes longer than a component run. CI keeps one component profile per job.
For one component, use `devenv --profile <profile> test`, such as `devenv --profile sync test` or `devenv --profile docs test`.

- Each `test` command runs lint and format checks before the component suites. Sync runs unit, database and integration suites in that order. Service-backed suites need local services, so run only the changed components.
- Run one task with `devenv --profile <profile> tasks run <task>`. The [development page](docs/internals/development.md#run-the-checks) lists the checks of each component.

### Without devenv

When `devenv` is missing, run the lint and the unit tests of each component that you changed.

```bash
cd sync && uv run --frozen ruff check src tests && uv run --frozen ruff format --check src tests && uv run --frozen pyrefly check
cd sync && uv run --frozen pytest tests/unit
cd console/ui && pnpm install --frozen-lockfile && pnpm test && pnpm lint && pnpm format:check && pnpm check
cd k6 && ../console/ui/node_modules/.bin/oxlint . && ../console/ui/node_modules/.bin/oxfmt --check .
cd provider && golangci-lint run ./... && go build ./... && go vet ./... && go test ./...
```

- `pytest` reads its settings from the environment. `devenv` sets them in the `env` block of `sync/devenv.nix`. Without `devenv`, export the keys of that block with placeholder values. The unit tests connect to no service. Database tests live in `sync/tests/database/`.
- `sync:lint` in `sync/devenv.nix` has more Python checks. They also run with `uv run --frozen`.
- The Lua checks, SQL lint and service-backed suites need `devenv`.
- CI runs component checks and suites for pull requests that match the path filters in `.github/workflows/ci.yaml`. Use those results for checks that you cannot run locally.

## Where the code is

| Path                                | Content                                                |
| ----------------------------------- | ------------------------------------------------------ |
| `proxy/`                            | OpenResty and Lua, the request path                    |
| `plugin/`                           | C, the `pg_data_proxy` core and its backend extensions |
| `sync/`                             | Python, DBOS workflows, DuckLake sync                  |
| `console/ui/`, `console/notebooks/` | SvelteKit console and the notebook site                |
| `chart/`                            | The chart, job scripts and role bootstrap template     |
| `k6/`                               | Load and end-to-end tests                              |
| `k3d/`                              | Local cluster values and test manifests                |
| `.github/`                          | CI actions, workflows and release scripts              |
| `provider/`                         | The Terraform provider of Data Proxy                   |
| `migrations/`                       | The Goose SQL migrations and the `db` profile          |
| `nix/`, `*/devenv.nix`              | The devenv profiles, processes and tasks               |
| `scripts/`                          | Nushell commands for developers and CI                 |
| `docs/`                             | The documentation                                      |

## Style by file

| Files                                                 | Section                                                                |
| ----------------------------------------------------- | ---------------------------------------------------------------------- |
| `proxy/**`                                            | [Lua](STYLEGUIDE.md#lua)                                               |
| `plugin/**/*.c`, `plugin/**/*.h`                      | [C](STYLEGUIDE.md#c)                                                   |
| `sync/**/*.py`                                        | [Python](STYLEGUIDE.md#python)                                         |
| `**/*.nu`                                             | [Nushell](STYLEGUIDE.md#nushell)                                       |
| `chart/**/*.yaml`, `chart/**/*.tpl`, `k3d/**/*.yaml*` | [Helm and k3d](STYLEGUIDE.md#helm-and-k3d)                             |
| `k6/**/*.js`, `k6/**/*.ts`                            | [k6](STYLEGUIDE.md#k6)                                                 |
| `.github/**/*.yaml`, `.github/**/*.yml`               | [GitHub Actions](STYLEGUIDE.md#github-actions)                         |
| `**/*.nix`, `devenv.*`                                | [Nix](STYLEGUIDE.md#nix)                                               |
| `**/*.sql`, `rbac.json`                               | [SQL](STYLEGUIDE.md#sql)                                               |
| `provider/**`                                         | [Go](STYLEGUIDE.md#go)                                                 |
| `console/ui/**`                                       | [TypeScript](STYLEGUIDE.md#typescript), [Svelte](STYLEGUIDE.md#svelte) |
| `console/notebooks/**`                                | [Notebooks](STYLEGUIDE.md#notebooks)                                   |
| `docs/**`, `README.md`                                | [Documentation](STYLEGUIDE.md#documentation)                           |
| Any test, any log line                                | [Tests](STYLEGUIDE.md#tests), [Logs](STYLEGUIDE.md#logs)               |

## Engineering guidance

Read the [style guide](STYLEGUIDE.md) and apply the [shared principles](STYLEGUIDE.md#principles) before the language-specific guidance. Use judgment about clarity and tradeoffs rather than inventing a prescription for each case.

Preserve security and data integrity. Remove transitional code and compatibility paths when APIs change. Update repository callers, tests and docs together. External clients must adjust to the current API.

Keep documentation an exact reflection of the codebase. Describe current behavior, not removed APIs or migration history. Migrations 00001–00037 remain immutable. Edit unreleased migrations 00038–00069 directly and refresh `migrations/SHA256SUMS`.

Verify the intended behavior through the component checks. Propose configuration corrections when a style diagnostic encourages worse code.

## Workflow

- Never push to `main`. A change reaches `main` only through a reviewed pull request.
- In an interactive session, never commit or push without explicit approval. Stage, summarize and wait.
- An autonomous agent commits and pushes to its own work branch, and opens a pull request. The approval applies to the merge into `main`.
- Use Conventional Commits. The types are `feat`, `fix`, `refactor`, `test`, `docs` and `chore`. Never use `ci` or `perf`. See [Git](STYLEGUIDE.md#git).
- Fix a flaky test at its cause, and add a test that reproduces it. Never add a retry.

The core contains no engine names, source type spellings, engine-specific RPCs or engine setting checks. `plugin/extensions/duckdb/` implements the public backend ABI.
Keep one internal header for each library. Backends include only their header, the public ABI and PostgreSQL headers.
