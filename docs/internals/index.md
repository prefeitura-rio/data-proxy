# Internals

**Read this when** you need the code map, an implementation reference or a starting point for a change.

This section is a guide to the codebase. It tells you where each part lives, how the parts connect and which behaviors surprise new developers. It does not replace the code. Read a page, then open the files that it names. Read the [Architecture](../architecture.md) page first for the system overview.

## Where the code is

The code map groups the runtime components, local tooling and deployment files by directory.

```mermaid
{{#include ../diagrams/code-map.mmd}}
```

| Directory | Language | Start reading at | Page |
| --- | --- | --- | --- |
| `proxy/src/proxy/` | Lua | `main.lua`, then `handler.lua` and `cache.lua` | [Proxy](proxy.md) |
| `plugin/src/` | C | `fdw.c`, then `scan.c`, `registry.c` and `stream.c` | [Plugins](plugin.md) |
| `plugin/extensions/duckdb/` | C | `src/duckdb.c` | [Backend registry](backends.md) |
| `sync/src/sync/` | Python | `dbos/workflows.py`, then `dbos/steps.py` | [Sync](sync.md) |
| `migrations/` | SQL | Newest file, and `rbac.json` | [Migrations](migrations.md) |
| `chart/` | Helm | `values.yaml`, then `templates/` | [Chart](chart.md) |
| `console/ui/` | SvelteKit | `src/routes/` | [Console](console.md) |
| `provider/` | Go | `main.go` | [Terraform](terraform.md) |

## Suggested reading order

1. [Development](development.md): start a local cluster and run the checks.
2. [Topology](topology.md): see which pods exist and how they connect.
3. [Serving](serving.md): learn who may read which row.
4. [Plugins](plugin.md), [Pushdown](pushdown.md) and [Backend registry](backends.md): follow one query inside PostgreSQL.
5. [Sync](sync.md) and [DuckLake tuning](ducklake.md): follow data from the source to the files.
6. [Database](database.md), [SQL templates](sql.md) and [Migrations](migrations.md): learn the stored objects.

## Terms

| Term | Meaning |
| --- | --- |
| Request role | The PostgreSQL role that PostgREST selects from the token. |
| Extension owner | The role that owns `pg_data_proxy`. Scans run as this role to read policy tables. |
| Backend | A handler that returns rows for a foreign table, for example `duckdb`. |
| Source selection | The part of a table that one backend must read for this request. |
| Row policy | The read-time filter that a backend applies from row rules, grants and token scope. |
| Generation | A counter that sync raises after a run. It invalidates cached answers. |

## All pages

| Topic | Pages |
| --- | --- |
| Local setup and checks | [Development](development.md), [Documentation authoring](docs-authoring.md), [Tests](tests.md) |
| Query execution | [Serving](serving.md), [Pushdown](pushdown.md), [Proxy](proxy.md), [Plugins](plugin.md) |
| Sync and publication | [Sync](sync.md), [Backend registry](backends.md) |
| Stored objects | [Database](database.md), [SQL templates](sql.md), [Migrations](migrations.md) |
| Browser runtime | [Console and notebooks](console.md) |
| Packaging and release | [Images](images.md), [Terraform](terraform.md), [Production deploys](promote.md) |
| Deployment and recovery | [Chart](chart.md), [Topology](topology.md), [Environment](environment.md), [Backups](backups.md), [Metrics](metrics.md) |
| Memory and files | [DuckLake tuning](ducklake.md) |
