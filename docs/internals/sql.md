# SQL Templates

**Read this when** you add or change a SQL template or a stored function.

| Job | Code |
| --- | --- |
| Sync templates | `sync/src/sync/templates/`, `sync/src/sync/templates.py` |
| Stored functions | `migrations/console/` |
| Chart calls | `chart/files/scripts/` |

> **Watch out**
> - Chart scripts keep no SQL. They call migration functions with bound psql variables.
> - Start each template with a plain Jinja comment.


Migrations own PostgreSQL provisioning, state writes and reconciliation queries. The DuckDB extension owns engine-specific RPCs and secret configuration.

Sync templates compose source queries and DuckDB operations under `sync/src/sync/templates/<target>/`.

## How a request becomes SQL

| Layer | Written in | Runs | Responsibility |
| --- | --- | --- | --- |
| Template | Jinja | At each sync run | Supplies table identifiers and column lists. |
| Access function | SQL and PL/pgSQL | At scan start | Resolves row policy and disjoint source selections. |
| Backend composer | C | At scan start | Renders authorized requests as DuckDB SQL. |
| Backend cursor | PostgreSQL SPI | During scan execution | Executes the query and returns batches through the backend routine. |

The [serving layer](../architecture.md#serving-layer) describes the request path. [Sync publication](sync.md#publication) describes foreign-table publication.

Keep logic in the layer that owns its inputs and execution lifetime. A source-query template supplies identifiers and column lists. Migration functions share PostgreSQL behavior without generating per-schema copies.

## Documenting SQL

Each SQL file documents itself in two places. A header comment describes the file. A `COMMENT ON` statement describes each persistent object that the file creates. PostgreSQL stores the comment in the catalog, so `\d+`, `pg_dump` and PostgREST show it. PostgREST uses the first line as the OpenAPI summary.

| Family | Header | Object comments |
| --- | --- | --- |
| Templates: `sync/src/sync/templates`, `sync/tests/templates` | A `{# ... #}` comment | `COMMENT ON` for each function, table and foreign table that persists |
| Migrations: `migrations/` | At most three `--` lines that state the change and the reason | `COMMENT ON` for each new object. Never edit an applied migration |
| Extension script: `plugin/*.sql` | A `--` purpose line before each statement | `COMMENT ON` for each function |
| Regression tests: `plugin/tests/regress/sql` | A `--` block with the title, the checks, the needs and how to read the output | None. A `-- ==== Check: ... ====` banner starts each group, and an `ok - ...` line in the output states each result |
| Test fixtures: `plugin/tests/postgrest/setup.sql` | At most six `--` lines and numbered banners | `COMMENT ON` for each object that tests read |

### Template headers

A template starts with one Jinja comment on one line. Jinja and minijinja use `{# ... #}`. Helm Go templates use `{{/* ... */}}`. The comment never reaches the rendered SQL.

```jinja
{# Describe an ingestion source table through DuckDB from PostgreSQL. #}
```

- The comment is one sentence that says what the template does. It stays under 88 characters, because SQLFluff[^sqlfluff] checks the length.
- The template does not list its inputs. Name each input so that the name states what it contains, such as `schema_name`, `parquet_path` or `retention_interval`.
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

Python binds parameters when it calls migration functions. Source-query templates still need identifier mappings. Deployment scripts use `run-sql` with psql variables for function calls.

## Macros and helpers

Reusable Jinja and minijinja macros live in `macros.*` files. Helm helpers live in `chart/templates/_*.tpl`. Keep their inputs and result semantics understandable to callers.

SQLFluff configuration supplies parsing context for template families. Keep those examples valid for the family they describe. The lint task checks Jinja templates and Goose[^goose] migrations separately. Migrations use the placeholder templater for `${ROLE}` syntax, with reserved-word role fixtures that require identifier quotes. The configured checks and [development commands](development.md#run-the-checks) define current verification.

## Publication

`migrations/console/00057_backend_read_path.sql` defines `data_proxy.publish()`. The template `sync/src/sync/templates/postgres/publish.sql` calls it. The function creates the foreign table and writes its serving metadata.

Read the [executor contract](plugin.md#executor-contract) before you add request fields or remote operations. Unsupported operations must fail, not become arbitrary SQL or silently incomplete results.

## SQL ownership

| Owner | Operations |
| --- | --- |
| `migrations/console/00063_sql_functions.sql` | RBAC loading and verification, application schema provisioning, workflow recovery, state writes and publication inspection. |
| `migrations/ducklake/00004_schema_provisioning.sql` | Catalog schema creation, reader grants, reader renames and catalog removal. |
| DuckDB extension SQL | Shared file listing and persistent DuckLake secret configuration. |
| Chart role template | Request roles and credentials before migrations run. |
| Sync templates | DuckDB operations, dynamic source queries and one-line PostgreSQL function calls. |

Worker functions run with caller privileges and revoke request-role grants. Shared serving RPCs retain permission, project, schema and encryption checks.

[^goose]: <https://github.com/pressly/goose>
[^sqlfluff]: <https://www.sqlfluff.com/>

## Related pages

[Database](database.md), [Migrations](migrations.md), [Sync](sync.md)
