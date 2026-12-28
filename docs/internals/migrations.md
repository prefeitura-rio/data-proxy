# Migrations

**Read this when** you add a migration or run Goose by hand.

| Job | Code |
| --- | --- |
| SQL files | `migrations/console/`, `migrations/ducklake/`, `migrations/bootstrap/` |
| Helper commands | `scripts/migrations.nu`, `scripts/db.nu` |
| Checksums | `migrations/SHA256SUMS` |

> **Watch out**
> - Never edit a released migration. Add a new one.
> - Refresh `migrations/SHA256SUMS` after each edit of an unreleased file.


## Goose and the local API

Run `migrate up`, `migrate status` or `migrate down` in the console shell with `PG_DATABASE_URL` set. Use `--database ducklake` and `DUCKLAKE_ADMIN_URL` for the catalog database. See [API examples](../examples.md) for authenticated requests to a deployed API.

Goose[^goose] reads the application database files from `migrations/console/` and the catalog database files from `migrations/ducklake/`. It records applied versions in `public.goose_db_version` in each database. Its files define extensions, schemas, tables, views, functions, triggers and request-role grants.

Migrations also define runtime provisioning and worker functions. Chart scripts pass current rules, schema names and runtime values as parameters. Only role bootstrap precedes migrations.

Engine-specific secret configuration and file listing belong to the DuckDB extension.

Create a file with `goose -dir migrations/console create <name> sql`. Write its Up and Down parts, including grants for any new console table, view or function. Never edit a file that a shared database already applied.

Add a file instead. `sync:lint:sql` checks SQLFluff[^sqlfluff] rules. It also runs `goose validate` on the `bootstrap`, `console` and `ducklake` directories.

`db:lint:checksums` rejects changed, missing and unlisted SQL files with `sha256sum`. `db:lint:squawk` lints the migration files that are new against `main`. Run `nu scripts/migrations.nu lint squawk --history`[^squawk][^nushell] to count the findings of every file by rule.

The older files keep their findings, because an applied file never changes. To see what a migration changes, run `nu scripts/migrations.nu diff --version <n>` inside `devenv --profile db shell`[^devenv] while `devenv --profile db up` runs. Start each file with a short header that states the change and why.

Add a `COMMENT ON` for each new persistent object, in the form that [Documenting SQL](sql.md#documenting-sql) describes. `db:lint:tbls` and `db:lint:comments` fail when a table, schema, function or procedure has no comment. They check the schemas `access`, `api`, `backends`, `config`, `data_proxy`, `postgrest`, `rbac`, `rls`, `schemas` and `syncs`.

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

## Named connection constraints

Migration `migrations/console/00045_rls_schema.sql` requires explicit connection definitions and schema mappings when `config.schemas` already contains rows.
The migration session must supply both settings:

| Session setting | Required content |
| --- | --- |
| `config.connections_document` | Complete deployment connection map, including each connection's `type` and non-secret `settings`. |
| `config.schema_connections` | Object mapping every existing physical schema name, such as `default__test`, to a connection name, such as `test`. |

For every existing schema, the mapped connection must exist. Its type and settings must match that schema's stored `source` and `settings`.
The migration rejects missing or mismatched mappings and rolls back its transaction. It never infers connection names from schema names or adapter types.
A fresh database has no existing schema rows to map.

`config.schemas.connection` references `config.connections.name` and cannot be null.
Only the owner can reconcile the deployment registry through `config.provision_connections`.
Provisioning rejects removal or adapter-type changes for any connection that a schema references.
Configuration API writes and imports require `connection` at the schema root. They do not accept schema-level `source` or `settings`.
See [Named connections](../k8s.md#named-connections) for the deployment document and credential mounts.

See [Initialization](../k8s.md).

[^devenv]: <https://devenv.sh/>
[^goose]: <https://github.com/pressly/goose>
[^nushell]: <https://www.nushell.sh/>
[^sqlfluff]: <https://www.sqlfluff.com/>
[^squawk]: <https://squawkhq.com/>

## Related pages

[Database](database.md), [Development](development.md#add-a-migration)
