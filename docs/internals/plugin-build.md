# Plugin build and release

**Read this when** you build the plugins, add a test or change CI for `plugin/`.

| Job | Code |
| --- | --- |
| Build | `plugin/Makefile`, `plugin/package.nix`, `nix/lib/plugin.nix` |
| Tests | `plugin/tests/regress/`, `plugin/tests/isolation/`, `plugin/tests/postgrest/` |
| Commands | `scripts/plugin.nu` |

## Test layout

One real PostgreSQL server runs every suite. It loads the core, the DuckDB plugin, `pg_duckdb` and the baked DuckDB extensions, like the image. The suites are `pg_regress`[^pg-regress] and isolation SQL files with expected output, and PostgREST/Hurl[^hurl] files:

```text
plugin/tests/
  regress/       SDK, publication, real DuckDB reads, DuckLake, policy and RPCs
  isolation/     real engine cancellation and timeout forwarding
  shared/
    fixtures/    SDK metadata and fixture authentication
  postgrest/     one flat folder: setup, cases and configuration variants
```

The PostgREST suite tests only PostgREST compatibility. It has one setup, one database and one set of cases. Each case file covers one theme:

| File | Theme |
| --- | --- |
| `select.hurl` | Projection, casts, names, views, NULL stripping and singular responses |
| `filter.hurl` | Operators, `in`, quantifiers and logic trees |
| `time.hurl` | Timestamp filters and time zones |
| `paging.hurl` | `limit`, `offset`, ranges, the response cap and counts |
| `response.hurl` | HEAD, CSV, preferences, profiles, plan, OpenAPI and the transaction preference |
| `relations.hurl` | Embeds, computed fields and aggregates |
| `security.hurl` | Roles, tokens, SQL authorization errors and row policy |

A `config-<variant>.hurl` file belongs to one server setting, and `--variant` selects it. `setup.sql` contains every fixture. `sign.sql` signs the test tokens.

Place a test in the DuckDB stack when execution requires the DuckDB handler or engine.
The suites run the complete production migration chain, including migration 1 and the backend installation in migration 62.
The PostgREST suite compares actual foreign-table results with native twin tables under production authorization.

The pushdown case reads the plan of each query. It checks which predicates, aggregates and orderings reach DuckDB and which stay in PostgreSQL, and it compares the rows with a native copy. It also generates 300 queries and 300 predicate trees and compares them with the native copy.

The failures case scans a foreign table whose DuckLake source is missing or has too few columns. After each failure, a scan of a healthy table must return every row.
A second backend in a test is the real DuckDB handler registered under another name, or a second DuckDB source.

No test uses a fake backend.
The extensions case loads every baked DuckDB extension without a download.

### Test tools and coverage

Only PostgreSQL regression tools and PostgREST/Hurl contain test assertions. Nushell[^nushell] prepares fixtures and runs those tools.
Only the PostgREST suite tests HTTP behavior. Its server loads the core and every plugin. The suite compares DuckLake foreign tables with their native twins.

PostgreSQL's `pgcrypto` signs disposable JWTs. The test stack needs no Python JWT helper.

PostgreSQL bundles `postgres_fdw`. Loopback connections test separate identities, cursor batches, rescans, remote EXPLAIN and reconnects.
Its planner is not an oracle for the `pg_data_proxy` planner. It supports writes and remote joins that `pg_data_proxy` does not implement.
Native tables remain the result oracle.

The isolation specifications coordinate independent sessions through locks and named steps.
The specification waits for a remote FETCH before cancelling the outer `postgres_fdw` scan.
That cancellation reaches a real DuckDB workload. A fast scan must still work afterward.
No test uses a fixed delay to guess when execution starts. PostgreSQL's isolation runner imposes the watchdog deadline.

### HTTP configurations and lifecycle checks

The fixture loader remains privileged. PostgREST connects as `http_authenticator`, a LOGIN NOINHERIT role with only the required request-role memberships.
JWTs cannot select the loader, an ungranted role or the separate controller role.
The timeout fixture configures the serving role.

The HTTP runner uses one serving connection in every configuration:

| Variant | Contract |
| --- | --- |
| `default` | Every case file, twice against one initialized database. The default commit behavior ignores transaction preferences. |
| `prepared` | The same two passes with prepared statements, plus a server-side prepared-statement observation |
| `noagg` | Disabled aggregate rejection |
| `noplan` | Disabled plan output and a successful ordinary read |
| `tx` | Read requests accept explicit transaction rollback preferences |
| `ignorepriv` | OpenAPI includes private metadata without granting table access |
| `noopenapi` | The server disables root metadata and permits table reads |
| `lifecycle` | Publication, relationship changes, NOTIFY, timeout settings and readiness recovery, twice |
| `pool` | A controlled advisory lock exhausts the serving pool while admin health remains available |

Focused commands select one configuration:

```bash
devenv --profile plugin shell -- nu scripts/plugin.nu postgrest --variant prepared
devenv --profile plugin shell -- nu scripts/plugin.nu postgrest --variant lifecycle
```

Shared cases include quantified filters, singular and null-stripped responses, Unicode identifiers, views, computed fields, nested relationships and aggregate casts.
OpenAPI assertions check foreign-table comments, types, filters and read-only operations.
Header checks distinguish exact counts, estimates, response caps, preferences, query cancellation and pool acquisition failures.

Lifecycle and pool checks use a separate localhost control server with its own non-superuser authenticator.
Only its controller role can execute the fixed SECURITY DEFINER fixture actions.
The serving authenticator cannot assume that role.

These controls never enter a production schema or image.
The lifecycle test publishes an actual foreign table. The DuckDB stack uses the production publisher.

It checks changed rows, relationships and OpenAPI after NOTIFY, then verifies removal.
A separate control connection changes role settings and restores them after the test.
Cache failure checks deliberately interrupt serving connections, observe readiness failure and verify recovery.

Only asynchronous observation requests use bounded Hurl retry options, such as waiting for a new schema generation or an advisory-lock wait.
Functional cases and mutation requests never use a global retry. No fixed delay guesses when a reload finishes.
Polling requests add variable wire traffic, so lifecycle request totals are not fixed coverage counts.

PostgreSQL signs the additional future-claim, unknown-role, ungranted-role, disabled-subject and audience-array JWT fixtures.
Positive write semantics, pg-safeupdate, alternate test frameworks and production control endpoints remain outside this stack.

## Build and test

`plugin/package.nix` exports the PostgreSQL server `postgres` and the backend packages `pg_data_proxy_extensions`. The core is internal to the server. The profile exposes the PostgreSQL image as `outputs.images.postgres`. Each extension directory has a validated OCI image `outputs.images.pg_data_proxy_<name>`:

```bash
devenv --profile plugin build outputs.images.postgres outputs.images.pg_data_proxy_duckdb
```

`plugin/package.nix` calls the `package.nix` of every directory in `plugin/extensions`. The directory name is the plugin name.
Add one `IMAGES` entry in `scripts/lib.nu` for each published backend, with ID `pg_data_proxy_<name>` and profile `plugin`.
Local builds and the CI matrix reject a backend directory without an entry. They share this list with chart release planning and image pins.

`nix/profiles/base.nix` passes the result to the profiles as the module argument `plugin`.
Build outputs, lint checks and image push tasks derive from the extension list. Native PostgreSQL uses packages from the same build definitions.

`scripts/plugin.nu` runs the suites in `plugin/tests/regress`, `plugin/tests/isolation` and `plugin/tests/postgrest`.

Each image depends on its component's format, compiler-warning, clang-tidy[^clang-tidy] and Cppcheck[^cppcheck] results.
The PostgreSQL image also depends on the core checks. The regression and isolation suites run locally, not in the image build.
These checks remain internal build dependencies, not additional devenv[^devenv] outputs.

Run both complete test stacks:

```bash
devenv --profile plugin test
```

Run the `pg_regress` and isolation suites, then the PostgREST suite. They need the disposable services:

```bash
devenv --profile plugin up -d
devenv --profile plugin tasks run plugin:test:regress
devenv --profile plugin tasks run plugin:test:postgrest
devenv --profile plugin down
```

The shared runner also accepts individual commands:

```bash
devenv --profile plugin shell -- nu scripts/plugin.nu regress
devenv --profile plugin shell -- nu scripts/plugin.nu postgrest
```

The regress and PostgREST commands own `pg_data_proxy_core`, `pg_data_proxy_regress`, `pg_data_proxy_catalog` and the temporary `pg_data_proxy_isolation` database.
Regression and HTTP commands remove their fixture databases even after failures.

Diffs use `$DEVENV_STATE/plugin/fixtures/results/`, with separate `runtime` and `application` directories.
Run service-backed suites sequentially. Never direct these commands at an application or production database.

## Build hardening

Both libraries build with a stack protector, fortified `libc` calls, zero-filled local variables, full RELRO, immediate binding and a non-executable stack. `nix/lib/plugin.nix` lists them in `hardeningEnable`. The Makefile sets the same flags for a build outside Nix. PGXS[^pgxs] already adds `-fvisibility=hidden`.

## Independent packages

`plugin/package.nix` builds the core and PostgreSQL. `plugin/extensions/duckdb/package.nix` builds only the DuckDB backend and consumes the public headers.
`nix/lib/plugin.nix` supplies their common builder, hardening and C checks.
`nix/images.nix` assembles the PostgreSQL and backend images from these packages.
Each library has one internal header and its own standalone PGXS Makefile.
The root Makefile never builds an extension.

Every plugin image uses `nix/lib/image.nix`, with `busybox`, CA certificates and the `postgres` user (`uid` 26). The output is an OCI layout with zstd-compressed layers. The registry and the node runtime must support zstd.

Its `/lib` contains the library and the LLVM bitcode, and `/share/extension` contains the control and SQL files. These are real files, not Nix store links, because CloudNativePG mounts them as extension volumes.
The image is the only way to distribute a plugin.

No tarball and no release asset exist.
The PostgreSQL image includes the compiled core package. CloudNativePG mounts the DuckDB image as an extension.

Image assembly uses the compiled libraries without recompiling them.
The image loads both libraries. Migration 62 creates the DuckDB extension after its platform schemas and registry exist.

## CI and release

One command tests both plugins in CI:

```bash
devenv --profile plugin test
```

The devenv task graph builds both images and their C checks first. Then it starts native PostgreSQL and object storage, and runs the `pg_regress`, `pg_isolation_regress`[^pg-isolation-regress] and Hurl/PostgREST suites on that one server. `devenv test` stops the services itself.

On main, the `push` matrix runs after the tests. It includes every backend extension and the PostgreSQL, jobs, proxy, console and sync images. Each entry runs `devenv --profile <profile> tasks run <profile>:push:<id>`, for example `plugin:push:pg_data_proxy_duckdb` or `chart:push:jobs`.

The task pushes the image with `crane push`[^crane] to `ghcr.io/<repository>-<id>`. The tag is the short commit hash, and `latest` follows it. The entry signs the image digest with cosign[^cosign] and attests its provenance.

Commit tags never move. PostgreSQL commit tags have the prefix `18-`.

The PostgreSQL image is `outputs.images.postgres`. It contains PostgreSQL 18, PostGIS, `pg_duckdb` and the core plugin. The chart mounts each backend from its own image.

The shared DuckDB extension registry lives in `nix/extensions/duckdb/`, including the matching `.info` files and repository metadata. `plugin/pg_duckdb/default.nix` installs the selected bundle. The native suites in `scripts/plugin.nu` verify backend loading and DuckDB extensions without network downloads.

The chart value `dataProxy.plugins` lists backend plugins with the extension `name`, `image` and plugin-owned `config`.
It requires `pg_data_proxy_duckdb`. `cluster-cnpg.yaml` renders extension names and images as `spec.postgresql.extensions`.
The chart renders every plugin configuration in the `<release>-plugins` ConfigMap and mounts it at `/plugins`. See [Plugin values](chart.md#plugin-values) for backend configuration and the fixed `sync.duckdb` worker settings.
The control file of the DuckDB plugin sets `module_pathname = 'pg_data_proxy_duckdb'` without `$libdir`, so PostgreSQL finds the library through the `dynamic_library_path` that CloudNativePG extends.

Local builds push the same Nix images to the local registry with `crane push --insecure`. Local tests use native Nix packages instead of these images.

### Build and storage requirements

The core and the DuckDB plugin build against the PostgreSQL 18.7 of the same nixpkgs lock as the PostgreSQL image. A new major version needs a new lock and a new image. The server of the image uses the glibc of that lock, so a database that an older image created can sort text differently. Reindex it, or restore it into a new cluster, before you switch a production cluster.

### Rollback

Restore matching PostgreSQL and backend images with a verified database recovery plan. Image changes do not reverse SQL migrations.
Preserve release images and immutable commit tags. See [Backups](backups.md).

### Native test PostgreSQL

`nix/services/postgres.nix` takes the server of `plugin/package.nix` with every extension added through `postgres.withPackages`, and runs it. It owns only the initialization, the settings and the process. `plugin/pg_duckdb/default.nix` patches the pg_duckdb release binary that `devenv.yaml` locks for x86_64 Linux, and puts the DuckDB extensions in `lib/pg_duckdb/extensions`.

It does not compile DuckDB.
A cold Nix cache can require a PostGIS dependency build. Later starts reuse those outputs.

The package files only describe builds. The suites run on the server, not in the image build.

The service initializes a fresh cluster in the profile state directory at each start.
It binds only to localhost, uses UTC and keeps DuckDB secrets inside the disposable cluster.
The server uses the DuckDB extensions and the repository keys that `nix/extensions/duckdb/default.nix` bakes. It downloads nothing and keeps the signature checks on.
The fixtures exercise actual extension installation through the production migrations.
PostgreSQL needs no container runtime.

### ARM

CI builds amd64 only. The plugin has no arm64 evidence yet. Add an arm64 job with its own build, tests and artifact before an arm64 image ships.

## Nix integration
The extension name is `pg_data_proxy`. It serves API foreign tables through registered backend handlers. See [`pg_data_proxy` development](plugin.md) for its executor contract and backend regression gate.

Nix builds each library independently. Each PGXS Makefile describes only its own extension.
`plugin/package.nix` builds PostgreSQL and the core. `plugin/extensions/duckdb/package.nix` builds the DuckDB backend.
`nix/images.nix` assembles their images and preserves their independent C checks.
`nix/lib/plugin.nix` supplies their common build, hardening and checks.

The images carry tested plugin builds rather than compiling C. See [plugin release](plugin-build.md#ci-and-release).

```bash
devenv --profile plugin build outputs.images.postgres outputs.images.pg_data_proxy_duckdb
```

These are the PostgreSQL image, which contains the core, and the DuckDB extension image. Every image depends on its component's five C checks.
The PostgreSQL image also depends on the C checks of the core.

Checks run on source copies and retain PostgreSQL warning exceptions with documented reasons.
Builds reject references to Nix store paths, so the libraries also load in the PostgreSQL image.
`plugin:lint:c` builds both validated images.

Git hooks and CI use the same build definitions.

The C code uses Kernighan and Ritchie style with four-space indentation and a limit of 120 columns. Only function braces occupy separate lines. For explicit formatting, run `clang-format -i`[^clang-format] with the source filenames you want to change. The formatter reads `plugin/.clang-format`. `.clang-tidy` defines the analysis policy.

Editors need a compilation database. Write it with `devenv --profile plugin tasks run plugin:compdb`. The task records both standalone Makefile builds and cleans their objects. No check reads `plugin/compile_commands.json`, and Git ignores it.

Missing tools fail the build and nothing downloads them. Nix supplies the PostgreSQL SDK, Clang tools and Cppcheck.

The plugin profile exposes only the plugin packages and their OCI layouts. The services live in `nix/services/`, and component profiles remain in their own folders.

[^clang-format]: <https://clang.llvm.org/docs/ClangFormat.html>
[^clang-tidy]: <https://clang.llvm.org/extra/clang-tidy/>
[^cosign]: <https://docs.sigstore.dev/cosign/>
[^cppcheck]: <https://cppcheck.sourceforge.io/>
[^crane]: <https://github.com/google/go-containerregistry/blob/main/cmd/crane/README.md>
[^devenv]: <https://devenv.sh/>
[^hurl]: <https://hurl.dev/>
[^nushell]: <https://www.nushell.sh/>
[^pg-isolation-regress]: <https://github.com/postgres/postgres/tree/master/src/test/isolation>
[^pg-regress]: <https://www.postgresql.org/docs/current/regress.html>
[^pgxs]: <https://www.postgresql.org/docs/current/extend-pgxs.html>

## Related pages

[Plugins](plugin.md), [Tests](tests.md), [Images](images.md)
