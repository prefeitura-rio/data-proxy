# Database Schema

This page describes the PostgreSQL schemas, the roles, the application tables and the DuckLake storage. [Data model](model.md) has diagrams of the tables.

CloudNativePG (CNPG) creates and maintains the core roles. Init-db installs extensions, creates the internal `data_proxy` schema, creates configured application schemas and creates access policy metadata.

## Schemas

A schema is an API that PostgREST serves, a rule that the APIs share, or private. The application database `data-proxy` contains:

| Schema | Kind | Contains |
| --- | --- | --- |
| `rbac` | Shared rule | The functions `load()`, `can()` and `reaches()` and the table `roles`, which Goose creates and fills from `migrations/rbac.json`. Every other schema calls it. PostgREST does not serve it. |
| `config` | API, served | The configuration tables `projects`, `schemas`, `tables` and private `rls`, the append-only `audit`, `catalog`, and the `current` and `rules` RPCs. |
| `rls` | Private | The row-rule helpers `list()`, `replace()`, `write()`, `groups()` and `reaches()`. The rules are in the table `config.rls`. PostgREST does not serve it. |
| `schemas` | Private | The whole-document tooling of the configuration: `export()`, `import()`, `parse()` and `rename()`. `config.current` calls it. PostgREST does not serve it, so none of its functions is a route. |
| `postgrest` | Private | The hooks of PostgREST: `pre_request()` and `reload()`. PostgREST does not serve it. |
| `syncs` | API, served | The sync views `runs`, `tasks`, `steps`, `logs`, `queues`, `errors`, `schedules` and `overview`, and the `run` and `schedule` RPCs. It also contains the tables `scope` and `error_log` that the sync engine writes, and the helpers of those RPCs. Each helper checks the token, and the request role runs only `sees`, `schedule_schema` and `username`, which the views call. |
| `api` | API, served | The views `health` and `synced`, and the `files` RPC. |
| `data_proxy` | Private | The `state`, `meta` and `backends` tables, and the functions that the `pg_data_proxy` extension calls by name: the foreign data wrapper handler and validator, `access`, `rpc_schema`, `invalidate_backends`, `publish`, `unpublish`, `published_tables` and `valid_backends`. Every other function lives in the schema of its subject: `config`, `schemas`, `syncs` or `postgrest`. |
| `dbos` | Private, owned by DBOS | The workflow tables. |
| `access` | API, served | The table `policies`, which stores the grants of every project, and the table `audit`, which records each change. A scope of one `ltree` column says what a grant covers. |
| One schema for each source schema | API, served | Foreign tables for synced tables. Shared RPCs live in `api`. |
| `public`, `duckdb` | Defaults | The goose version table, the extensions, and the objects of `pg_duckdb`. |

A source schema has a physical name, which is `<project>__<short name>`, also in the project `default`. The name always has two underscores, so it never equals the name of a schema of the system. The S3 folder of its files is the short name in `default`, and `<project>_<short name>` in another project. A check on `config.schemas` refuses these names.

The `ducklake` database contains one metadata schema for each source schema, with the same name. The private `provision` schema contains catalog lifecycle functions. It is a separate database because the catalog has its own owner, `ops`, and its own read-only login, `duckdb`.

DBOS stays in the application database. The console views join `dbos.workflow_status` with `syncs.scope` and `data_proxy.state`, and PostgreSQL cannot join across databases. POST `/rpc/run` with `action: "start"` and the `reload_proxy` trigger enqueue a workflow with `dbos.enqueue_workflow()`, and the trigger does it in the same transaction as the edit. A second database in the same cluster would share the write-ahead log and the disks, so it would isolate nothing. If the workflow load ever hurts the serving layer, move DBOS to its own CNPG cluster. Then let the console read workflow state through a second API.

## Shared objects

| Object | Purpose |
| --- | --- |
| `postgis` | BigQuery `GEOGRAPHY` support. |
| `pg_duckdb` | Executes DuckDB scans and reads SeaweedFS Parquet. |
| `ltree` | The paths of projects, schemas and tables in the view `config.catalog`. |

Create `postgis` before `pg_duckdb`, and do not create both in one transaction. After `CREATE EXTENSION pg_duckdb`, PostgreSQL rejects catalog changes in the same transaction, so `CREATE EXTENSION postgis` fails with `permission denied to create "pg_catalog.geometry_dump"`. Migration 00001 creates `postgis` first and runs outside a transaction.

The function `postgrest.pre_request()` is not an extension. It mirrors the JSON Web Token (JWT) claims into PostgreSQL session settings. The schema `postgrest` also contains `reload()`, which tells PostgREST to read the schema again. PostgREST does not serve the schema.

## Application schema

Each configured schema contains `pg_data_proxy` foreign tables with native API column types.
The DuckDB extension supplies `api.current_snapshot()`, `api.changes()` and `api.files()` without per-schema SQL functions.
The backend implements source execution and policy filtering.
Nested and VARIANT columns declare `jsonb`.

Sync stores serving signatures on foreign tables and updates `data_proxy.meta` in the same transaction.
The `view_count` field counts served foreign tables.

Read foreign tables through table endpoints and use native PostgREST aggregate selects.
Planned and estimated counts follow [native PostgREST semantics](proxy/pushdown.md#counts) instead of proxy exact-count rewriting.

PostgreSQL stores no materialized application rows. The DuckDB backend reads the local instance's DuckLake catalog and Parquet files in S3 storage.

## DuckLake storage

DuckLake uses one catalog per configured schema, in the `ducklake` database of the CNPG cluster:

```text
database ducklake, schema <project>__<schema>   # Catalog metadata
s3://<bucket>/<catalog-path>/<data-prefix>/    # Parquet data
```

The `ducklake.catalogPath` chart value sets the S3 root, with default `ducklake`.
The data prefix is the short schema name for project `default` and `<project>_<schema>` for other projects.
`sync/src/sync/ducklake.py` defines this layout.

DBOS sync workers write the catalogs as the `ops` role, through the primary. Streaming replication copies them to every standby. pg_duckdb opens the catalog of its own instance read-only, as the `duckdb` role. See [Serving layer](architecture/serving.md#ducklake-read-path).

The catalog contains DuckLake metadata, not PostgreSQL application rows. DuckLake table configuration uses `SET PARTITIONED BY` and `SET SORTED BY` for partition and RLS-related columns.

[Database roles and grants](grants.md) describes the roles, the security and the pushdown of the predicates and the S3 access.
