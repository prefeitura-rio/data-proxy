# SQL Templates

Sync templates live under `sync/src/sync/templates/<target>/`. Deployment templates live under `chart/files/templates/postgres/`. This page describes their rendering and input contracts.

## How a request becomes SQL

| Layer | Written in | Runs | Responsibility |
| --- | --- | --- | --- |
| Template | Jinja | At each sync run | Supplies table identifiers and column lists. |
| Static function | PL/pgSQL | At each request | Reads request state and prepares the DuckDB query. |
| Dynamic SQL | `format()` and bound parameters | At each request | Executes the prepared operation with explicit identifier and value semantics. |

The [serving layer](architecture/serving.md) describes the request path. The [sync layer](architecture/sync.md) describes how synchronization installs generated functions.

Keep logic in the layer that owns its inputs and execution lifetime. A table-specific template supplies schema information. A static function can share runtime behavior without generating another copy for every table.

## Documenting SQL

Each SQL file documents itself in two places. A header comment describes the file. A `COMMENT ON` statement describes each persistent object that the file creates. PostgreSQL stores the comment in the catalog, so `\d+`, `pg_dump` and PostgREST show it. PostgREST uses the first line as the OpenAPI summary.

| Family | Header | Object comments |
| --- | --- | --- |
| Templates: `sync/src/sync/templates`, `chart/files/templates`, `sync/tests/templates` | A `{# ... #}` comment | `COMMENT ON` for each function, table and foreign table that persists |
| Migrations: `migrations/` | At most three `--` lines that state the change and the reason | `COMMENT ON` for each new object. Never edit an applied migration |
| Extension script: `plugin/*.sql` | A `--` purpose line before each statement | `COMMENT ON` for each function |
| Regression tests: `plugin/tests/*/regress/sql` | A `--` block with the title, the checks, the needs and how to read the output | None. A `-- ==== Check: ... ====` banner starts each group, and an `ok - ...` line in the output states each result |
| Test fixtures: `plugin/tests/*/postgrest/setup.sql` | At most six `--` lines and numbered banners | `COMMENT ON` for each object that tests read |

### Template headers

A template starts with one Jinja comment on one line. Jinja and minijinja use `{# ... #}`. Helm Go templates use `{{/* ... */}}`. The comment never reaches the rendered SQL.

```jinja
{# Create an API foreign table with private scan and aggregate readers. #}
```

- The comment is one sentence that says what the template does. It stays under 88 characters, because SQLFluff checks the length.
- The template does not list its inputs. Name each input so that the name states what it holds, such as `schema_name`, `parquet_path` or `retention_interval`.
- Give an input a suffix that states its form when the form matters, such as `_literal` for a SQL literal and `_name` for an identifier.
- Put a longer explanation in a `{# ... #}` block that follows the header, next to the statement that it explains.

### Object comments

```sql
COMMENT ON FUNCTION postgrest.pre_request() IS
$$Check the request claims before PostgREST runs the query
PostgREST calls it on every request.
Raises 42501 when the role cannot reach the project.$$;
```

- Line 1 is a summary of at most ten words, with no final period.
- Later lines state who may call the object, what it returns and what it raises.
- Use `'...'` for one line and `$$...$$` for several lines.
- Never write a secret in a comment. Every connected role can read it.
- Keep each sentence under 25 words.

## Parameters and mappings

Keep the caller's context and the template's variables consistent. Distinguish SQL identifiers, literal values, types and paths because their rendering semantics differ.

Use dedicated quoting for identifiers and bound parameters for data values. Dynamic PL/pgSQL uses `%I` for identifiers, `%L` for SQL literals and `USING` for bound values. Avoid assembling quoting rules through string replacement.

Python prepares sync context mappings. Deployment scripts render a template with one context record and execute it through `execute-sql` in the deployment library. That boundary preserves SQL error handling and the template context.

## Macros and helpers

Reusable Jinja and minijinja macros live in `macros.*` files. Helm helpers live in `chart/templates/_*.tpl`. Keep their inputs and result semantics understandable to callers.

The existing `name_array` helper renders plain names as a text array. Use the representation that the receiving SQL operation expects.

SQLFluff configuration supplies parsing context for template families. Keep those examples valid for the family they describe. The lint task checks Jinja templates and Goose migrations separately. Migrations use the placeholder templater for `${ROLE}` syntax, with reserved-word role fixtures that require identifier quotes. The configured checks and [development commands](dev/index.md#run-the-checks) define current verification.

## Internal scan boundary

`postgres/views/create_foreign_table.sql` creates API foreign tables. `create_executor.sql` and `create_aggregate.sql` create private scan and aggregate readers in the application schema. Both readers import `scan_body` from `postgres/views/macros.sql` with the per-table mapping context.

The shared body owns authorization, row policy, source planning and snapshot selection. Internal scans accept typed predicate and ordering packets. They ignore HTTP filter documents and preserve rows for local SQL rechecks. Fallback readers append both source streams in PostgreSQL and disable remote ordering and aggregation. Nested and VARIANT columns declare `jsonb` on the foreign table. Their readers return `text`, and the scan converts it. The scan rejects any other difference between reader and foreign table columns with SQLSTATE `42804`. Legacy `/rpc/agg`, `/rpc/hll` and per-table entry points no longer exist in served schemas.

`executor_function_mapping` binds the private function to one configured table. Its length-safe name includes a digest of the schema and table identity. Reconciliation includes the rendered definition in the serving signature and repairs a missing callback even when configuration stays unchanged.

Read the [executor contract](dev/plugin.md#executor-contract) before adding request fields or remote operations. Unsupported operations must fail, not become arbitrary SQL or silently incomplete results.
