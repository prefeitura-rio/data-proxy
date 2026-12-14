# Database Schema

This page describes the PostgreSQL schemas, the roles, the application tables and the DuckLake storage. [Data model](model.md) has diagrams of the tables.

CloudNativePG (CNPG) creates and maintains the core roles. Init-db installs extensions, creates the internal `data_proxy` schema, creates configured application schemas and creates access policy metadata.

## Schemas

A schema is an API that PostgREST serves, a rule that the APIs share, or private. The application database `data-proxy` contains:

| Schema | Kind | Contains |
| --- | --- | --- |
| `rbac` | Shared rule | The functions `load()`, `can()` and `mine()` and the table `roles`, which Goose creates and the `configure-db` job fills from `rbac.toml`. Every other schema calls it. PostgREST doesn't serve it. |
| `config` | API, served | The configuration tables `projects`, `schemas`, `tables` and private `rls`, the append-only `audit`, `catalog`, and the `current` and `rules` RPCs. |
| `rls` | Private | The row-rule helpers `list()`, `replace()`, `write()`, `groups()` and `reaches()`. The rules are in the table `config.rls`. PostgREST doesn't serve it. |
| `schemas` | Private | The whole-document tooling of the configuration: `export()`, `import()`, `parse()` and `rename()`. `config.current` calls it. PostgREST doesn't serve it, so none of its functions is a route. |
| `postgrest` | Private | The hooks of PostgREST: `pre_request()` and `reload()`. PostgREST does not serve it. |
| `syncs` | API, served | The sync views `runs`, `tasks`, `steps`, `logs`, `queues`, `errors`, `schedules` and `overview`, and the `run` and `schedule` RPCs. It also holds the tables `scope` and `error_log` that the sync engine writes, and the helpers of those RPCs. Each helper checks the token, and the request role runs only `sees`, `schedule_schema` and `username`, which the views call. |
| `api` | API, served | The views `health` and `synced`, and the `files` RPC. |
| `console` | API, served | Three wrappers for one release: the views `health` and `synced`, and the `permissions` function. An older provider calls them. A later migration drops the wrappers and the schema. |
| `data_proxy` | Private | The `state` and `meta` tables of the engine, the routing and reload functions, and the maintenance procedures. |
| `dbos` | Private, owned by DBOS | The workflow tables. |
| `access` | API, served | The table `policy`, which stores the grants of every project, and the table `log`, which records each change. A scope of one `ltree` column says what a grant covers. |
| One schema for each source schema | API, served | The foreign tables and schema-scoped RPCs of synced tables. |
| `public`, `duckdb` | Defaults | The goose version table, the extensions, and the objects of `pg_duckdb`. |

A source schema has a physical name, which is `<project>__<short name>`, also in the project `default`. The name always has two underscores, so it never equals the name of a schema of the system. The S3 folder of its files is the short name in `default`, and `<project>_<short name>` in another project. A check on `config.schemas` refuses these names.

The `ducklake` database contains one metadata schema for each source schema, with the same name. It's a separate database because the catalog has its own owner, `ops`, and its own read-only login, `duckdb`.

DBOS stays in the application database. The console views join `dbos.workflow_status` with `syncs.scope` and `data_proxy.state`, and PostgreSQL can't join across databases. POST `/rpc/run` with `action: "start"` and the `reload_proxy` trigger enqueue a workflow with `dbos.enqueue_workflow()`, and the trigger does it in the same transaction as the edit. A second database in the same cluster would share the write-ahead log and the disks, so it would isolate nothing. If the workflow load ever hurts the serving layer, move DBOS to its own CNPG cluster. Then let the console read workflow state through a second API.

## Shared objects

| Object | Purpose |
| --- | --- |
| `postgis` | BigQuery `GEOGRAPHY` support. |
| `pg_duckdb` | Executes DuckDB scans and reads SeaweedFS Parquet. |
| `ltree` | The paths of projects, schemas and tables in the view `config.catalog`. |

The function `postgrest.pre_request()` isn't an extension. It mirrors the JSON Web Token (JWT) claims into PostgreSQL session settings. The schema `postgrest` also holds `reload()`, which tells PostgREST to read the schema again. PostgREST does not serve the schema. The old names `data_proxy.pre_request()` and `data_proxy.reload_postgrest()` stay as wrappers for one release.

## Application schema

Each configured schema contains foreign tables and schema-scoped helpers:

| Object | Purpose |
| --- | --- |
| `<schema>.<table>` | `pg_data_proxy` foreign table with native API column types. |
| `<schema>.snapshot()` | Current DuckLake snapshot ID after scope checks. |
| `<schema>.changes("table", bigint, bigint)` | Authorized DuckLake change feed. |
| `<schema>.<table>_dl_fn(...)` | Private DuckLake source helper. |
| `<schema>.<table>_bq_fn(text, text)` | Private BigQuery fallback helper. |

Private `read_<digest>(jsonb)` and `agg_<digest>(jsonb)` readers live in the application schema, `data_proxy` by default.
They share authorization, row policy, snapshot selection and source planning. PostgreSQL merges fallback row streams and executes their ordering and aggregates locally.
Nested and VARIANT columns declare `jsonb`. Private readers return JSON text, and PostgreSQL converts it at the foreign-table boundary.

Sync stores serving signatures on foreign tables and updates `data_proxy.meta` in the same transaction.
The console retains the `view_count` field name for compatibility, but it counts foreign tables.

The cutover removes `/rpc/agg`, `/rpc/hll` and `/rpc/<table>_fn` from served schemas. Use table endpoints and native PostgREST aggregate selects.
Planned and estimated counts follow [native PostgREST semantics](proxy/pushdown.md#counts) instead of proxy exact-count rewriting.

PostgreSQL stores no materialized application rows. Private readers call DuckDB, which reads the local instance's DuckLake catalog and Parquet files in SeaweedFS.

## DuckLake storage

DuckLake uses one catalog per configured schema, in the `ducklake` database of the CNPG cluster:

```text
database ducklake, schema <schema>   # DuckLake catalog metadata
s3://<bucket>/ducklake/<schema>/     # DuckLake Parquet data
```

DBOS sync workers write the catalogs as the `ops` role, through the primary. Streaming replication copies them to every standby. pg_duckdb opens the catalog of its own instance read-only, as the `duckdb` role. See [Serving layer](architecture/serving.md#ducklake-read-path).

The catalog contains DuckLake metadata, not PostgreSQL application rows. DuckLake table configuration uses `SET PARTITIONED BY` and `SET SORTED BY` for partition and RLS-related columns.

[Database roles and grants](grants.md) describes the roles, the security and the pushdown of the predicates and the S3 access.
