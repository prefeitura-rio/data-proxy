# Development

**Read this when** you set up a machine, run a check or send a change for review. Read [Internals](index.md) for the architecture and the code map.

## What do you want to do?

| I want to | Go to |
| --- | --- |
| Install the tools and test my setup | [Set up](#set-up) |
| Run the whole system on my machine | [Create the local cluster](#create-the-local-cluster) |
| Run the tests of the code that I changed | [Run the checks](#run-the-checks) |
| Open the console on my machine | [Run the console locally](#run-the-console-locally) |
| Change a database table or function | [Add a migration](#add-a-migration) |
| Update the dependencies | [Update dependencies](#update-dependencies) |
| Write or publish documentation | [Documentation authoring](docs-authoring.md) |
| Send my change for review | [Commit and review](#commit-and-review) |

| Job | Code |
| --- | --- |
| Profiles and tasks | `devenv.nix`, `*/devenv.nix`, `nix/profiles/` |
| Cluster commands | `scripts/cluster.nu`, `k3d/` |
| Dependency update | `nix/update.nix` |
| CI | `.github/workflows/ci.yaml` |

> **Watch out**
> - Run commands inside `devenv`. A plain shell may lack the tools or the environment.
> - Each component profile starts its own services. The default profile starts none.

## Set up

1. Install Podman and enable its Docker-compatible socket.
2. Install devenv[^devenv].
3. Run `devenv --profile docs test`. This checks your setup and takes little time.
4. Open the page of the component that you change. The [index](index.md#where-the-code-is) lists them.

Each component has a devenv profile. Run a command in a profile with `devenv --profile <name> shell -- <command>`.

| Profile | Use |
| --- | --- |
| `default` | All component tools and the cluster commands. |
| `sync`, `proxy`, `console`, `provider` | Checks, suites and local services of one component. |
| `plugin` | Build and test the PostgreSQL plugins. |
| `db` | Check SQL, permissions, checksums and database documentation. |
| `chart` | Lint and test the Helm chart. |
| `docs` | Preview, build and check the documentation. |
| `tools` | Check workflows, scripts, secrets and commit syntax. |
| `ci` | Build and publication tools. |

## Create the local cluster

The cluster runs the whole system in k3d. It needs the BigQuery emulator on your host. No Google login or key is necessary.

1. In one terminal, start the emulator: `devenv up bigquery`.
2. In a second terminal, enter the shell: `devenv shell`.
3. Create the cluster: `cluster up`.
4. Test the whole system: `cluster k6 e2e`.

`cluster up` checks the emulator before Helmfile. The emulator reads `sync/config/seed.toml` and serves `test.datasets.*` over TLS.
The command writes the cluster configuration to the ignored file `k3d/.kubeconfig`. It does not change your default kubeconfig.
It installs KEDA, k6[^k6], Istio, SeaweedFS, Keycloak, PostgreSQL, Valkey, PostgREST and Data Proxy.

| Command | Work |
| --- | --- |
| `cluster sync` | Applies the current local image tag. |
| `cluster sync --build` | Builds and pushes new local images, then applies them. |
| `cluster down` | Stops the cluster. Run `cluster down` and `cluster up` again when the Helm install fails. |
| `cluster` | Lists every command. |

Before a release, run `cluster k6 e2e` to test the whole system. Run `cluster k6 load` to test the latency gates and KEDA.

## Run the checks

Pick the command that matches your change.

| I changed | Run | Main tools |
| --- | --- | --- |
| `sync/` | `devenv --profile sync test` | `ruff`, `pyrefly`[^pyrefly], `vulture`[^vulture], `sqlfluff`[^sqlfluff], `goose validate`[^goose], `pytest` |
| `proxy/` | `devenv --profile proxy test` | Selene[^selene], LuaLS[^luals], `stylua`[^stylua], `busted` |
| `plugin/` | `devenv --profile plugin test` | `pg_regress`, Hurl[^hurl], clang-tidy |
| `console/` | `devenv --profile console test` | `svelte-check`[^svelte-check], Oxlint[^oxlint], `oxfmt`[^oxfmt], `vitest` |
| `chart/` | `devenv --profile chart test` | Helm lint, Helm unit tests, Kubeconform |
| `migrations/` | `devenv --profile db test` | Squawk[^squawk], checksums, the `rbac.json` check |
| `provider/` | `devenv --profile provider test` | `golangci-lint`[^golangci-lint], Go tests |
| `docs/` | `devenv --profile docs test` | Vale[^vale], mdBook[^mdbook], Lychee[^lychee] |
| Workflows or Nushell[^nushell] scripts | `devenv --profile tools test` | `nu-lint`[^nu-lint], workflow lint, `cog check`[^cocogitto] |
| Everything | `devenv --profile default test` | All of the above, in sequence. It stops at the first failure. |

Each `test` command runs the lint and format checks first, then the suites. A profile starts and stops its own services.
Run one task with `devenv --profile <profile> tasks run <task>`. A task name has the form `<component>:lint:<check>`, such as `sync:lint:ruff`.

CI runs one component profile for each job. [Tests](tests.md#ci-job-selection) shows which change selects which job.

Git hooks run the same lint checks when you commit. A hook only checks and never changes a file. Fix the file by hand and commit again.
`ripsecrets`[^ripsecrets] blocks a commit that contains a secret. `prek`[^prek] runs the hooks.

See [Lint policy](#lint-policy) for which findings block a check.

## Run the console locally

```bash
devenv --profile console up
```

This also starts the notebook server, which a test run skips.

Add `-d` to run in the background, wait with `devenv processes wait` and stop with `devenv down`. Open `http://console.localhost:13001/console`, or run `devenv --profile console tasks run console:open:browser`.

Sign in as `admin` (role `dp_admin`, schema `test`) with the password `admin`. The browser tests use these ten users with the password `web-test`. The last two columns show their token claims.

| User | Role | Project | Schemas |
| --- | --- | --- | --- |
| `web_admin` | `dp_admin` | `default` | `test` |
| `web_console` | `dp_console` | `default` | `test` |
| `web_api` | `dp_api` | `default` | `test` |
| `web_policy` | `dp_policy` | `default` | `test` |
| `web_other` | `dp_console` | `default` | `other` |
| `web_root` | `dp_admin` | `default` | `*` |
| `web_norole` | None | `default` | `test` |
| `web_project` | `dp_admin` | `e2eproj` | `*` |
| `web_history` | `dp_admin` | `history` | `*` |
| `web_operator` | `dp_platform` | `*` | `*` |

> **Watch out**
> - No sync worker runs, so a sync run that you start stays `ENQUEUED`.
> - A worker for the queues `control` and `schedules` runs, so cancel, resume and the schedule actions work.

## Add a migration

Preserve applied migration history. Use Goose to create an Up and Down migration, including permissions and object comments.
Follow [Migrations](migrations.md) for commands, checksums and SQL checks.

## Update dependencies

Run the manual update task from the repository root:

```bash
devenv --profile ci tasks run ci:update
```

The task refreshes these items, in this order:

1. Nix inputs.
2. Python and Node lockfiles.
3. Go modules.
4. The four application dependency hashes.

Lua libraries follow the Nix inputs. The task respects the declared version constraints and the Python and Node release-age limits.
Fixed source URLs and exact version pins stay the same. Update those declarations yourself when you select a new version.

The task creates no commit, push or pull request. Review the staged and unstaged changes, then run the affected suites before you commit.
See [dependency hashes](images.md#refresh-dependency-hashes) for package-specific updates.

## Commit and review

1. Keep each change focused and run the affected component checks.
2. Use Conventional Commits.
3. Never push to `main`. Open a reviewed pull request.
4. In an interactive session, get approval before you commit or push.

See the [repository workflow](https://github.com/prefeitura-rio/data-proxy/blob/main/AGENTS.md#workflow) and [Git style](https://github.com/prefeitura-rio/data-proxy/blob/main/STYLEGUIDE.md#git).

## Lint policy

Compiler, type, security, resource-handling and repository-integrity failures block a check. Formatters check the format and never change a source file.
Each tool configuration decides its diagnostics. There is no second style catalog.

| Tool | Blocks | Stays advisory |
| --- | --- | --- |
| NuLint | Syntax errors, runtime hazards and process failures. | Naming, layout and simplification suggestions. |
| Vale | Spelling errors, contractions, semicolons and the sentence and paragraph limits. | Other wording suggestions. |
| Commit check | Invalid Conventional Commit syntax in the recent history. It ignores merge commits. | None. |

Invalid tool configuration and failed tools also block a check. Book builds and link validation block publication.

Pass the configuration to NuLint yourself, because it does not find the file:

```bash
nu-lint --config .nu-lint.toml scripts/
```

The configuration keeps the runtime checks active. It disables advice that changes literal matching, drops exit-status checks or redesigns established command interfaces.

The chart suite validates rendered resources with pinned Kubernetes and CRD schemas from the Nix store. The test command uses unreachable HTTP proxies to catch accidental schema downloads. Refresh the schema inputs with:

```bash
devenv update kubernetes-schemas
devenv update crd-schemas
```

`utils.mkChecks` in `nix/lib/default.nix` declares the checks, the group task and the hook of each profile from one table.

## Development tools

| Tool | Purpose |
| --- | --- |
| goose | Sets up the application database and the catalog database. |
| k6 | Runs load tests and end-to-end checks of a cluster. |
| Hurl | Runs the HTTP tests of the PostgREST suite. |
| devenv | Manages the local environment on Nix. It starts services and runs tasks. |
| prek | Runs the Git hooks. |
| Cocogitto | Validates Conventional Commits and manages component versions, changelogs and tags. |

## Related pages

[Tests](tests.md), [Documentation authoring](docs-authoring.md), [Images](images.md)

[^cocogitto]: <https://docs.cocogitto.io/>
[^devenv]: <https://devenv.sh/>
[^golangci-lint]: <https://golangci-lint.run/>
[^goose]: <https://github.com/pressly/goose>
[^hurl]: <https://hurl.dev/>
[^k6]: <https://grafana.com/docs/k6/latest/>
[^luals]: <https://luals.github.io/>
[^lychee]: <https://lychee.cli.rs/>
[^mdbook]: <https://rust-lang.github.io/mdBook/>
[^nu-lint]: <https://codeberg.org/wvhulle/nu-lint>
[^nushell]: <https://www.nushell.sh/>
[^oxfmt]: <https://oxc.rs/docs/guide/usage/formatter.html>
[^oxlint]: <https://oxc.rs/docs/guide/usage/linter.html>
[^prek]: <https://prek.j178.dev/>
[^pyrefly]: <https://pyrefly.org/>
[^ripsecrets]: <https://github.com/sirwart/ripsecrets>
[^selene]: <https://github.com/Kampfkarren/selene>
[^sqlfluff]: <https://www.sqlfluff.com/>
[^squawk]: <https://squawkhq.com/>
[^stylua]: <https://github.com/JohnnyMorganz/StyLua>
[^svelte-check]: <https://github.com/sveltejs/language-tools/tree/master/packages/svelte-check>
[^vale]: <https://vale.sh/>
[^vulture]: <https://github.com/jendrikseipp/vulture>
