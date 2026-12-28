# Style Guide

These guidelines explain how to make engineering decisions in this repository. They describe intent and tradeoffs, rather than prescribe every code shape.

## How to use this guide

Read the surrounding code and understand its constraints before changing it. Follow useful existing patterns, and explain a deliberate departure when another approach serves the code better.

Use judgment when principles compete. Prefer the choice that makes behavior, ownership and failure easier to understand. Explain the tradeoff instead of adding a rule for each exception.

Security, data integrity and explicit contracts protect users. Treat those constraints differently from preferences about naming or layout. The [development guide](docs/internals/development.md) describes project procedures and checks.

Tool configuration owns formatting and static-analysis settings. A diagnostic is feedback, not permission to distort code. Propose a targeted configuration correction when a check conflicts with clear, correct code.

## Principles

- Understand the problem before choosing a mechanism. Fix the root cause rather than its visible symptom.
- Prefer deletion, native features and installed dependencies before adding abstractions or custom infrastructure.
- Keep changes cohesive and reviewable. Separate unrelated work and preserve behavior outside the intended change.
- Give each fact and responsibility a clear owner. Share authoritative definitions instead of maintaining competing copies.
- Keep decisions separate from effects where that improves reasoning and testing. Make mutable state, resource lifetimes and concurrency ownership explicit.
- Build abstractions around actual contracts and reuse. Avoid scaffolding for hypothetical callers or future implementations.

### Naming and comments

Choose names that describe an operation or domain concept. Use consistent terms, preserve distinctions that matter, and avoid filler that adds no meaning.

Choose name length for scope and context, not a fixed character count. A short receiver can be clear. A value that crosses several stages needs enough context to remain recognizable.

A constructor can use a name such as `makeState` or `makePlan`. A conversion can use `decodeClaims`. Judge the meaning rather than impose a prefix or suffix template.

Keep a helper when its name, contract or boundary improves understanding. A single caller alone neither requires inlining nor justifies extraction.

Comments explain intent, contracts and constraints beyond declarations and control flow. Keep useful inline explanations. Avoid narrating individual expressions or repeating declarations.

Respect language conventions and names that external interfaces require. Keep module interfaces deliberate and implementation details local to their owner.

### Safety and API changes

- Keep credentials outside source, images, logs and exported artifacts. Require deliberate secret configuration and use identities with the permissions they need.
- Validate data where it crosses a trust boundary. Reject unsupported input forms rather than accepting obsolete APIs.
- Distinguish identity from authorization. Enforce access policy at the authoritative boundary rather than trusting client claims as permission state.
- Parameterize SQL values and use dedicated quoting for identifiers. Keep elevated execution narrow and control its name-resolution context.
- Preserve isolation between users, projects and representations in shared caches. Deploy matching components together when their protocols change.
- Break APIs when the design requires it. Update repository callers and tests in the same change. External clients must adjust.
- Remove transitional code, compatibility wrappers, aliases and duplicate input formats. Do not retain an obsolete contract for an older client.
- Preserve stored data and applied migration history. Edit unreleased migrations directly, but never rewrite deployed migrations.

### Errors and resources

Distinguish expected failures from programming errors. Give callers a useful recovery contract, preserve error identity, and add context where it helps locate the failed operation.

Keep native diagnostics when they already explain the failure. Avoid wrappers that only repeat an error, and avoid catches that conceal defects or turn failure into apparent success.

Keep resource ownership visible. Close or release resources at the boundary that owns them, and propagate cancellation and deadlines through I/O operations.

## Logs

Use logs to explain operational events and failures. Include stable identifiers that let an operator follow an operation without exposing sensitive values.

Choose severity for the event, not for emphasis. Distinguish normal lifecycle events, skipped work, recoverable problems and terminal failures.

Use the logging facilities of the component so context and output stay consistent. Preserve machine-output contracts when another tool consumes the output.

Keep external tool output intact when its format belongs to that tool. Parse it only when the integration has a defined need and contract.

See [metrics and logging](docs/internals/metrics.md) for deployed log formats and operational context.

## Tests

Test observable behavior at the smallest boundary that provides useful evidence. Test owned decisions and integration contracts rather than reproducing a dependency's implementation.

Cover meaningful normal, failure and boundary cases. Include defaults when they affect behavior or safety. Use descriptive cases and tables when they make the scenarios easier to compare.

Choose assertions that prove the contract. Avoid coupling tests to incidental layout, private storage or an entire registry when only one behavior matters.

Keep tests independent and deterministic. Control clocks and randomness. Test pure logic directly. Use real servers for service behavior, including PostgreSQL, PostgREST and Redis. Do not use mocks or fake backends.

Wait for a condition that proves the current action completed. Avoid signals left by earlier actions and arbitrary delays. Use a deliberate observation window when absence is the behavior under test.

Fix flaky behavior at its cause and preserve a reproducing case. Never conceal a failed test by adding a retry.

The [test guide](docs/internals/tests.md) owns commands, fixtures, suite organization and service requirements.

## Python

Use types and explicit parameters to make data flow and alternatives understandable. Validate external data at boundaries, and use lightweight models for trusted internal data.

Keep domain logic near its owner. Choose functions or objects for the responsibilities they clarify, not for a prescribed flow pattern or line count.

Protect the event loop from blocking operations. Keep concurrent resource ownership and time conversions explicit.

Follow Python conventions for imports, privacy and documentation. The project configuration defines formatter, analyzer and test settings.

## Lua

Apply this section to proxy Lua.

Keep request decisions understandable without nginx state or network access where possible. Concentrate effects at explicit boundaries and inject them where isolation helps testing.

Make shared mutable state deliberate. Keep coupled helpers local, and share values or utilities when they represent a real common concept.

Use OpenResty facilities and installed libraries when they improve the implementation. Use a parser for structured syntax rather than a collection of fragile string operations.

Prefer inference, annotations and runtime narrowing to type casts. Keep a cast only at a library boundary with insufficient type information, and explain why.

Describe important module interfaces and table shapes so LuaLS can check their use. Use objects for meaningful state or lifecycle responsibilities rather than making every module a class.

Avoid blocking I/O in the request path. Preserve authorization and cache-isolation contracts during refactoring.

The [development guide](docs/internals/development.md) owns dependency and type-library setup. The [proxy architecture](docs/architecture.md#serving-layer) describes request boundaries.

## C

Apply this section to the C code of the PostgreSQL plugin.

Keep one internal header per library: `plugin/src/pg_data_proxy.h` for the core and `plugin/extensions/duckdb/src/pg_data_proxy_duckdb.h` for DuckDB.
Keep the public backend and core-service ABIs in `plugin/include/pg_data_proxy_backend.h`. Backend libraries must not include core internal headers.

Name public ABI types with the PgDataProxy prefix and entry points with the `pg_data_proxy_` prefix.
Keep backend extension helpers in `backends` as `<extension>__<object>`. Reserve `__` for helpers, not backend registry names.

The core contains no engine names, source type spellings, engine-specific RPCs or engine setting checks.
Backend capabilities declare exact source representations. The core forwards opaque backend settings without interpretation.

Use PostgreSQL facilities before writing a helper. Memory contexts, `List`, `Bitmapset`, `StringInfo`, the node macros and the built-in conversion functions already cover most needs. Use PostgreSQL macros instead of defining implementation macros.

Iterate a `List` with `foreach_ptr`, `foreach_node`, `foreach_int` or `foreach_oid` first. Use `for_each_from` when the loop skips the head. Use a plain `for` loop only for data other than a `List`. Examples include arrays, `TupleDesc` attributes, `Bitmapset` members, strings and enum ranges.

Keep every cast and every conversion visible. Write each comment for the contract of the function, and keep the lint settings in `plugin/.clang-tidy` and `plugin/package.nix` as the owner of formatting and warnings.

The [plugin guide](docs/internals/plugin.md) describes the files and the checks.

## Nushell

Use typed command contracts and structured pipelines to make transformations clear. Make ordering explicit for external side effects.

Use native file and parsing commands before adding wrappers. Handle missing values and deferred fallbacks deliberately, and preserve external command exit status.

Keep command descriptions concise and examples useful to callers. Execute deterministic examples in isolation. Never execute publishing, credential or database operations merely to test documentation.

Developer command modules such as `scripts/chart.nu` expose typed `def main` subcommands. Invoke them through Nushell. They need no shebang or single top-level `try`. Preserve external failures at each command boundary, and keep shared helpers in `lib.nu`.

Sequential scripts such as `scripts/backend.nu`, `scripts/db.nu` and `scripts/diagrams.nu` follow the deployed-script structure.
Write a deployed sequential script with a `#!/usr/bin/env nu` line and a one-line purpose comment. Let one script do one thing, with `wait.nu` as the exception. Wrap its body in one `try` whose catch ends in `fail`. A deployed `def main` command follows the same error-handling contract inside its entry point.

Keep imports within the files that each deployment actually ships. Explain domain-specific SQL and orchestration contracts at their implementation boundary.

## Nix

Keep environments reproducible through pinned inputs and explicit dependencies. Make build inputs visible to Nix so the sandbox can track them.

Keep component ownership, configuration and resource allocation clear. Prefer native module, task and process features over another orchestration layer.

Keep component builds in `package.nix` and development environments in `devenv.nix`. Use plain modules for shared environment setup. Keep source pins in `devenv.yaml` and dependency hashes with their owning packages. Refresh `devenv.lock` through `devenv update`, not manual edits.

Assemble every container image in `nix/images.nix` through the shared builder in `nix/lib/image.nix`. Keep application packages independent of image assembly. Keep shared extension definitions in `nix/extensions/`. PostgreSQL extension packages use `nix/lib/plugin.nix`. DuckDB consumers select names from the registry in `nix/extensions/duckdb/`.

Use bindings when their names clarify intent. Prefer direct commands over generated wrappers when a wrapper adds no contract or behavior.

Keep development and test initialization consistent. Make intentional interactive differences explicit, and keep checks free from source-file mutations.

Document useful module and function contracts with native [Nix documentation conventions](https://github.com/NixOS/rfcs/blob/master/rfcs/0145-doc-strings.md). Avoid headings and type descriptions that merely restate a declaration.

The [environment guide](docs/internals/development.md) owns profile layout, task names, lifecycle dependencies and cache behavior.

## Helm and k3d

Keep chart defaults in `chart/values.yaml` and local cluster overrides in `k3d/values/`. Share template logic through named Helm helpers. Keep runtime scripts in `chart/files/scripts/`, not inline YAML bodies.

Test rendered resources and configuration overrides, including disabled workloads and security settings. Set an explicit image in a test that verifies image forwarding, rather than repeating the default image tag. Preserve stored data and verify the deployment procedure.

## k6

Write scenarios in JavaScript with JSDoc types for shared contracts. Keep request, authentication and cluster helpers in `k6/lib/`. Let scenario checks prove observable service behavior.

Wait for explicit readiness and completion conditions within bounded timeouts. Restore changed cluster settings and remove test resources during cleanup, including after failures. Keep load profiles separate from end-to-end journeys.

The [test guide](docs/internals/tests.md#end-to-end-and-load-tests) owns k6 commands and execution requirements.

## GitHub Actions

Pin external actions to full commit hashes. Give each job only the permissions and credentials it needs. Keep secrets outside command arguments and logs, and restrict publishing to trusted events and branches.

Update `.github/filters.yaml` when a component gains a dependency that affects its checks. Keep release gates explicit about successful prerequisites, intentional skips, failures and cancellation. Keep release scripts in `.github/workflows/scripts/` and let Cocogitto select versions.

## SQL

Use database constraints, transactions and appropriate types to protect data integrity. Prefer set-based operations that express the work directly.

Keep SQL composition auditable. Parameterize values, quote identifiers through dedicated APIs, and avoid duplicating quoting logic or building fragments that hide inputs.

Keep elevated functions narrow and give them a controlled search path. Describe mutation and volatility accurately so callers and the optimizer can rely on the contract.

Separate reusable domain logic from query-specific composition. Preserve applied migrations rather than changing history to match a new implementation.

Start each template with a plain Jinja comment, and document each persistent object with `COMMENT ON`. The [SQL template guide](docs/internals/sql.md#documenting-sql) lists the rule for each file family and describes rendering and input contracts. [Database documentation](docs/internals/database.md) and [authorization documentation](docs/internals/serving.md#schema-and-row-authorization) describe storage and access boundaries.

## Go

Keep transport, domain and Terraform adaptation responsibilities separate. Make interfaces describe actual boundaries rather than speculative implementations.

Pass contexts through I/O calls and preserve useful error identity when adding operation context. Keep request-specific state outside long-lived objects.

Use idiomatic types, names and documentation. Keep names recognizable in their scope, and avoid changing an unrelated interface to satisfy a local naming diagnostic.

Use controlled HTTP and clock boundaries in tests. The [provider guide](docs/internals/terraform.md) owns build, acceptance-test and release procedures.

## TypeScript

Validate runtime input before treating it as trusted typed data. Derive types from validation schemas where that prevents drift, and keep unsafe assertions narrow and explicit.

Keep credentials and authorization on the server. Separate data loading and effects from pure transformations with independent tests.

Use typed failure contracts when callers can recover, and preserve diagnostics for failures that prevent an operation. Follow framework entry-point conventions and keep module exports deliberate.

Let compiler and formatter configuration own mechanical syntax choices. Use comments for contracts and reasoning rather than to narrate expressions.

## Svelte

Use the framework's reactivity model. Derive values from their sources rather than synchronizing duplicate state, and clean up effects that interact with external systems.

Choose keys that preserve meaningful item identity. Extract components for cohesive responsibilities and useful reuse, not to satisfy a fixed script or template length.

Make forms accessible and resilient. Use shared interaction patterns for pending state, errors and destructive actions so the user can understand what happened.

Use shared visual primitives and semantic theme tokens. Keep presentation, routing and live-data behavior consistent with the surrounding console.

## Notebooks

Keep credentials outside notebook content and artifacts. Use scoped grants rather than expanding the notebook's access to deployment state.

Validate the origin and sender of messages and restrict the destination origin. Treat embedded and parent applications as distinct trust boundaries.

Respect the notebook framework's data-flow constraints. The [notebook internals](docs/internals/console.md#notebook-runtime) describes the current bridge and execution model.

## Documentation

Write for the reader's task. Use clear, focused prose, consistent terminology and realistic examples that expose no sensitive data.

Use Simplified Technical English. Use one term for one meaning and write full forms instead of contractions.

Limit sentences to 25 words and paragraphs to six sentences. Use periods rather than semicolons. Use active voice and present tense. Do not use passive, perfect or progressive verb forms. Do not retain one-off cutover scripts or release notes in reference pages. Describe current behavior instead.

Make documentation an exact reflection of the current codebase. Update docs with every contract change and remove outdated paths, commands and historical migration instructions. Verify claims, commands and links against actual behavior. Give each fact an authoritative home, and link or include it elsewhere instead of maintaining copies.

Keep user guides as flat Markdown files in `docs/`. Put implementation and developer references in `docs/internals/`.
Keep `docs/internals/development.md` specific to the development process.

Keep the path from a reader's question to the answer short. Separate explanation, procedures and reference material when they serve different needs.

Choose diagrams that answer a useful question. Keep labels readable, relationships clear and color meaningful without making color the only signal.

The [documentation workflow](docs/internals/docs-authoring.md#write-the-docs) owns mdBook navigation, includes, diagram generation and publication checks. Prose-tool configuration owns mechanical editorial checks.

## Git

Keep commits cohesive and explain intent, consequences and migration needs. Review the actual diff rather than relying on file names or generated summaries.

Use the configured Conventional Commit conventions because release automation consumes that metadata. Let the release tools own generated versions and changelogs.

Follow the [repository workflow](https://github.com/prefeitura-rio/data-proxy/blob/main/AGENTS.md#workflow) for review and authorization.
