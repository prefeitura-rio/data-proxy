# Database Schema

**Read this when** you add a table, a schema or a function, or you need to know what PostgREST serves.

This page describes the PostgreSQL schemas, the roles, the application tables and the DuckLake storage. [Data model](#data-model) has diagrams of the tables.

| Job | Code |
| --- | --- |
| Migrations | `migrations/console/`, `migrations/ducklake/`, `migrations/bootstrap/` |
| Role rules | `migrations/rbac.json` |
| Checksums | `migrations/SHA256SUMS` |
| Schema provisioning | `chart/files/scripts/provision.nu` |

> **Watch out**
> - PostgREST serves only the schemas under "Served by PostgREST" below. Private schemas have no route.
> - Migrations 00001 to 00037 never change. Edit only unreleased ones and refresh `SHA256SUMS`.

CloudNativePG (CNPG) creates and maintains the core roles. The `migrate-db` Job installs extensions, creates the internal `data_proxy` schema and creates access policy metadata. The `provision` Job creates configured application schemas.

## Schemas

A schema is an API that PostgREST serves, a rule that the APIs share, or private. The application database `data-proxy` contains these schemas.

### Served by PostgREST

| Schema | Contains |
| --- | --- |
| `config` | The configuration tables, the deployment registry `connections`, the `audit` log, `catalog`, and the `current` and `rules` RPCs. |
| `syncs` | The sync views, the `run` and `schedule` RPCs, and the tables `scope` and `error_log`. |
| `api` | The views `health` and `synced`, and the `files` RPC. |
| `access` | The grants table `policies` and its change log `audit`. |
| One schema for each source schema | Foreign tables for synced tables. Shared RPCs live in `api`. |

Details of these schemas:

- `config` has the read-only registry `connections`, the tables `projects`, `schemas` and `tables`, and the private table `rls`. `audit` is append-only.
- `syncs` has the views `runs`, `tasks`, `steps`, `logs`, `queues`, `errors`, `schedules` and `overview`. The sync engine writes `scope` and `error_log`.
- Each `syncs` helper checks the token. The request role runs only `sees`, `schedule_schema` and `username`, which the views call.
- A scope of one `ltree` column in `access.policies` says what a grant covers.

### Private

PostgREST serves none of these schemas, so none of their functions is a route.

| Schema | Contains |
| --- | --- |
| `rbac` | The functions `load()`, `can()` and `reaches()`, and the table `roles`. Every other schema calls it. |
| `rls` | The row-rule helpers `list()`, `replace()`, `write()`, `groups()` and `reaches()`. The rules are in `config.rls`. |
| `schemas` | Document helpers `export()`, `import()`, `parse()` and `rename()`. Provisioning functions `add()`, `remove()`, `plan()`, `proxy()`, `scopes()` and `catalog_path()`, plus the `cleanup()` procedure. |
| `postgrest` | Request hook `pre_request()`, schema reload `reload()`, served-schema configuration `serve()` and replication wait `wait_for_standbys()`. |
| `data_proxy` | The tables `state`, `meta` and `backends`, and the functions that the extension calls by name. |
| `dbos` | The workflow tables. DBOS owns them. |

- Goose[^goose] creates `rbac.roles` and fills it from `migrations/rbac.json`.
- The `data_proxy` schema contains the foreign data wrapper handler, validator and `invalidate_backends` trigger. Request helpers include `access` and `requests`.
  Publication helpers include `publish`, `unpublish`, `published_tables` and `valid_backends`.
- `rpc_schema` supplies HTTP context to the DuckDB snapshot and change functions. The approximate-count wrapper uses an explicit schema argument.
- Every other function lives in the schema of its subject: `config`, `schemas`, `syncs` or `postgrest`.

### Defaults

| Schema | Contains |
| --- | --- |
| `public`, `duckdb` | The goose version table, the extensions, and the objects of `pg_duckdb`. |

A source schema has a physical name, which is `<project>__<short name>`, also in the project `default`. The name always has two underscores, so it never equals the name of a schema of the system. The S3 folder of its files is the short name in `default`, and `<project>_<short name>` in another project. A check on `config.schemas` refuses these names.

The `ducklake` database contains one metadata schema for each source schema, with the same name. The private `provision` schema contains catalog lifecycle functions. It is a separate database because the catalog has its own owner, `ops`, and its own read-only login, `duckdb`.

DBOS stays in the application database. The console views join `dbos.workflow_status` with `syncs.scope` and `data_proxy.state`, and PostgreSQL cannot join across databases. POST `/rpc/run` with `action: "start"` and the `reload_proxy` trigger enqueue a workflow with `dbos.enqueue_workflow()`, and the trigger does it in the same transaction as the edit. A second database in the same cluster would share the write-ahead log and the disks, so it would isolate nothing. If the workflow load ever hurts the serving layer, move DBOS to its own CNPG cluster. Then let the console read workflow state through a second API.

## Shared objects

| Object | Purpose |
| --- | --- |
| `postgis` | BigQuery `GEOGRAPHY` support. |
| `pg_duckdb` | Executes DuckDB scans and reads SeaweedFS Parquet. |
| `ltree` | The paths of projects, schemas and tables in the view `config.catalog`. |

Under the C locale, non-ASCII table labels do not produce an `ltree` path in `config.catalog`.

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
Planned and estimated counts follow [native PostgREST semantics](pushdown.md#counts).

PostgreSQL stores no materialized application rows. The DuckDB backend reads the local instance's DuckLake catalog and Parquet files in S3 storage.

## DuckLake storage

DuckLake uses one catalog per configured schema, in the `ducklake` database of the CNPG cluster:

```text
database ducklake, schema <project>__<schema>   # Catalog metadata
s3://<bucket>/<catalog-path>/<data-prefix>/    # Parquet data
```

The `ducklake.catalogPath` field in the `pg_data_proxy_duckdb` configuration under `dataProxy.plugins` sets the S3 root, with default `ducklake`.
The data prefix is the short schema name for project `default` and `<project>_<schema>` for other projects.
`sync/src/sync/ducklake.py` defines this layout.

DBOS sync workers write the catalogs as the `ops` role, through the primary. Streaming replication copies them to every standby. pg_duckdb opens the catalog of its own instance read-only, as the `duckdb` role. See [DuckLake read path](#ducklake-read-path).

The catalog contains DuckLake metadata, not PostgreSQL application rows. DuckLake table configuration uses `SET PARTITIONED BY` and `SET SORTED BY` for partition and RLS-related columns.

[Database roles and grants](database.md#database-roles-and-grants) describes the roles, the security and the pushdown of the predicates and the S3 access.

## DuckLake read path

Each PostgreSQL schema has one DuckLake catalog. The catalog is a metadata schema with the same name, in the `ducklake` database of the CNPG cluster. Two roles use the database:

| Role | Used by | Access |
| --- | --- | --- |
| `ops` | The sync workers, through the `-rw` Service. | Owns the database and creates the metadata schemas. |
| `duckdb` | `pg_duckdb` in every PostgreSQL instance. | Reads every metadata schema. Cannot write. |

A catalog reaches the readers in this order:

1. The writer (a sync worker) commits a snapshot to the primary.
2. CNPG streaming replication copies the catalog to every standby.
3. A `pg_duckdb` backend attaches the catalog of its own instance through `localhost`.

A backend that attached earlier sees a new snapshot at the start of its next query. Nothing refreshes the readers, and nothing restarts PgDog.

The DuckDB secrets `ducklake_catalog_pg` (the PostgreSQL login of the catalog) and `ducklake_catalog` (the catalog itself) contain the address and the credentials. The `configure-ducklake` step of the `provision` Job writes them as persistent secrets to the shared volume. The same Job sets default privileges, so `duckdb` can read every metadata schema that `ops` creates later.

The writer writes the Parquet files before it commits the snapshot, so a catalog never points at a missing file. A standby can be a few seconds behind the primary. Snapshot expiration keeps the files that an older snapshot uses. See [Publication](sync.md#publication).

## DuckLake pieces

DuckLake has six pieces. Each piece lives in one place, and one layer writes it.

| Piece | Where it lives | Written by | Read by |
| --- | --- | --- | --- |
| Catalog | `ducklake` database, one metadata schema for each source schema | Sync workers (`ops`, primary) | `pg_duckdb` (`duckdb`), and the console for file lists |
| Data files | S3, under the [catalog path](#ducklake-storage) | Sync workers | `pg_duckdb`, and notebooks through signed links |
| `pg_duckdb` | Extension in every PostgreSQL instance | The image | The DuckDB backend of foreign tables |
| DuckDB in the workers | Sync worker process, with the DuckLake extension | None | The publish step, to commit snapshots |
| DuckDB secrets | Shared volume `<release>-duckdb`, `/duckdb/secrets` | The `provision` Job | Every PostgreSQL instance |
| Signer keys | Table `signer.keys` in `ducklake` | The console | The console, to sign file links |

See [Data model](database.md#data-model) for the tables.

## Configuration document functions

`config.current()` builds it from the tables with `schemas.export()`, and `POST /rpc/current` imports with `schemas.import()`. The `schemas` schema contains configuration document helpers and internal provisioning functions. PostgREST does not expose that schema directly.

The configuration RPCs call its import and export helpers under request-role permissions. Only the owner runs `schemas.rename()`. Queries can restrict its projects and schemas without widening the caller's scope. It omits optional null values.

## Initialization internals

```mermaid
{{#include ../diagrams/install-jobs-sequence.mmd}}
```

Goose creates what changes only with the code:

- the extensions `postgis`, `pg_duckdb` and `ltree`
- the `data_proxy` schema: the state tables, the reload functions, the pre-request function and the maintenance procedures
- the `rbac` functions and `config` tables
- the `syncs` views and functions for runs and schedules
- the `api` objects `health`, `synced` and `files`
- the grants to the request roles
- in the catalog database, the table of the sealed keys and the privileges of the catalog reader

CNPG creates `rbac`, and the bootstrap migration creates `anon`, `dp_api` and the `serving` and signer logins, before the console migrations run. After migration functions exist, the `configure-ducklake` step of `provision` supplies secrets to those functions. Migration 64 loads `migrations/rbac.json` and verifies the roles. Migrations define the recovery procedure. Each recovery call supplies the application name.

Goose records each applied file in `public.goose_db_version` of its database. Between `-- +goose ENVSUB ON` and `-- +goose ENVSUB OFF`, it fills the role names, such as `${AUTH_USER_ROLE}`, from the Job. The scripts quote every role identifier. A missing value stops initialization.

The database Job waits for request roles before DBOS and Goose run. Workers and recovery wait for the database Jobs of the current release.

`provision` also exists as a suspended CronJob, `<release>-provision`, that a Job comes from when a schema changes (see [Run a Job on demand](chart.md#run-a-job-on-demand)). On install and upgrade, it does these steps:

- It reconciles the deployment connection document into `config.connections` and the DuckDB source registry in one transaction.
- It reads schema and table configuration from the database. The API, Terraform and console manage that configuration.
- For each configured schema, it creates the catalog reader role before the application schema. The application schema marks completed creation, so another run can detect unfinished work.
- It sets `pgrst.db_schemas` on the `serving` login to the data schemas, then `config`, `syncs`, `api` and `access`. The first schema is the default PostgREST profile.
- It reloads PostgREST only when the list changes and restores the previous list if the reload fails.

The database waits until every standby replays the change, then sends a `NOTIFY` on the `pgrst` channel.

`provision` rereads configuration for up to three passes to handle edits during reconciliation.

PostgREST serves a schema that an editor adds within seconds. The job removes obsolete schema files first, then the catalog and its reader role, then the application schema. The application schema marks completed removal, so another run can detect unfinished work. See [Console](../console.md#remove-a-table-or-a-schema).

## Data model

This page shows the tables that Data Proxy owns. Each diagram has every column of its tables. A line joins a column to the column that it references. The crow's foot marks the table that has the reference.

A line is a foreign key or an additional relationship from the `application` section of `docs/.tbls.yaml`. The diagrams show no views and no functions. See [Database Schema](database.md) for those.

`devenv --profile console tasks run docs:diagrams`[^devenv] writes the database diagrams to `docs/diagrams/` from the running local console databases. This page includes those files through mdBook[^mdbook], without a second copy of their source. The generator leaves this page unchanged. Run it after a schema change. See [Development](development.md).

### Application database

The application database `data-proxy` has four groups of tables. Each group has its own diagram.

#### Configuration

```mermaid
{{#include ../diagrams/config-tables.mmd}}
```

`projects`, `schemas`, `tables` and `rls` store the sync configuration. A table belongs to one schema, and a row rule (`rls`) belongs to one table. The name of a schema is `<project>__<schema>`. `audit` records every change of these four tables, and nobody can change or delete a row of it.

The deployment registry `config.connections` stores connection names and adapter types. Each configured schema references one connection. See [Configuration](console.md#configuration-tables) and [Changes](../console.md#history-and-imports).

#### Sync

```mermaid
{{#include ../diagrams/sync-tables.mmd}}
```

The schema `syncs` exposes the sync runs, schedules and control functions. `error_log` has the engine errors. `scope` links a workflow to the schemas and tables that a sync run covers. The views use it to show a user only the sync runs of its own schemas.

#### Engine

```mermaid
{{#include ../diagrams/engine-tables.mmd}}
```

`data_proxy.state` has the state of each synced table as JSON. `meta` stores routing metadata, columns and row-rule mappings for published foreign tables. `backends` is the backend registry, and `backends.duckdb__sources` lists the sources of the DuckDB backend. See [Backend registry](backends.md).

#### Rules and access policy

```mermaid
{{#include ../diagrams/access-tables.mmd}}
```

- **Rules (`rbac`):** `roles` has the permissions of each role, filled from `rbac.json`. `revision` is a single row with a counter. The proxy reads the counter to find a change of the rules.
- **Access policy (`access`):** `policies` has exact-unit and typed-interval grants for subjects, in scopes of one `ltree` column. `audit` records each change. A trigger writes the log. See [Authorization](serving.md#schema-and-row-authorization).

The `data_proxy` and `config` tables do not reference each other with foreign keys. `scope.schema_name` and `audit.schema_name` carry the name of a schema, and nothing enforces it.

### Catalog database

Data Proxy owns `signer.keys` in the `ducklake` database. It stores one storage access key and sealed secret for each schema.

```mermaid
{{#include ../diagrams/catalog.mmd}}
```

The console reads these keys to sign file links. See [Notebook file access](console.md#what-scopes-the-links).

### External dependencies

DBOS owns the workflow tables. Data Proxy starts workflows through `dbos.enqueue_workflow()` and controls them through the DBOS SDK. The owned `syncs.scope` table links workflow identifiers to the schemas and tables of a sync run. See [Control a run and a schedule](../console.md#runs-and-schedules).

DuckLake owns its catalog metadata. Data Proxy reads selected metadata for file access, sorting and partitioning, but the diagrams omit that internal schema. See [DuckLake storage](database.md#ducklake-storage).

## Database roles and grants

This page describes the PostgreSQL roles, the security of the functions, the pushdown of the predicates and the S3 access. [Database Schema](database.md) describes the schemas.

### Roles

| Role | Purpose |
| --- | --- |
| `anon` | The role of a request without a token. It has no access to application data. |
| `dp_api`, `dp_policy`, `dp_console`, `dp_admin`, `dp_platform` | One role for each role of `rbac.json`. A token switches to the role of its `role` claim. The other request roles are members of `dp_api` and share its grants. `rbac.can()` and `rbac.reaches()` decide what each role may do. |
| `serving` | The login of the serving layer (`auth.servingRole`). PostgREST and the PgDog pool connect with it. The recovery readiness probe also uses it, but the recovery process uses `ops`. It is `NOINHERIT` and a member of `anon` and of every `dp_*` role. It has no rights of its own and only switches into the request role of the token. The first migration of `migrations/bootstrap` creates it with the password of its Secret. No token can switch to it. |
| `ops` | The owner of both databases (`cnpg.db.user`). It is the login of every internal workload: the sync workers, the recovery deployment, the chart jobs, the backup, and the autoscaler. It is a superuser. pg_duckdb disables local filesystem access for every other role, and DuckDB loads its extensions and writes its persistent secrets there. It owns the `SECURITY DEFINER` functions that run DuckDB. No token can switch to it. |
| `duckdb` | The read-only login of the catalog database. pg_duckdb uses it to read the metadata schemas. |

The bootstrap migration creates `anon` and `dp_api`. Migration 64 creates the other `dp_*` roles as `ops`, so a new role in `rbac.json` needs no chart change.

The Secret of a login has the name `<release>-cnpg-<role>`: `-cnpg-ops`, `-cnpg-serving` and `-cnpg-duckdb`. The bootstrap migration creates the `serving` login and sets its password, `provision` records `pgrst.db_schemas` on it, and the PgDog users Secret carries it.

### Security and predicate pushdown

The core resolves access from `access.policies` and the request claim settings. The dispatcher invokes trusted backends in the extension-owner context.
The DuckDB backend renders the allowed-row predicate before reading Parquet.

An `rls` rule on a list column, such as `ARRAY<STRING>`, gives a row to a user. At least one value of the list must match a grant.

Each backend receives the authorized policy in its typed request. See [Security](../security.md).

Foreign scans retain all columns for local rechecks. Compatible predicates and single-source ordering can execute remotely, while PostgreSQL retains pagination.
Multiple-backend requests retain local ordering and aggregation. See [Query pushdown](pushdown.md).
Reconciliation publishes foreign tables and their metadata through `data_proxy.publish`.

### S3 access

The chart creates an S3 secret from `S3_ACCESS_KEY` and `S3_SECRET_KEY`. pg_duckdb uses the configured DuckDB S3 secret to read DuckLake Parquet.

The chart mounts each source connection's credential Secret at `/sources/<name>/key.json` in PostgreSQL and selected sync workers.
The non-secret plugin files in `/plugins` name the Secret of each connection. Without a Secret, the adapter uses workload identity.
The DuckDB backend resolves named connections through its source registry. Ingestion resolves the schema's connection name through the plugin configuration.
See [Named connections](../k8s.md#named-connections) for values and the separate storage bootstrap identity.

### Request authorization

Migration 64 loads the file into the `rbac` schema. The pre-request function copies the claims into session settings and calls `rbac.load()`, which sets the permissions of the role for the request. `rbac.can('<permission>')` answers whether the role has a permission, and `rbac.reaches('<schema>')` answers whether a schema is in the `schemas` claim. Both read settings, so they work inside `SECURITY DEFINER` functions too. A name that the file does not list raises an error, so a typo in the code fails loudly.

CloudNativePG (CNPG) manages the roles `ops` (the owner and a superuser), `duckdb` (the read-only catalog login), `rbac`. The bootstrap migration creates `anon`, `dp_api` and the `serving` and signer logins, because CNPG resets the memberships of a managed role. Migration 64 creates the other `dp_*` roles as `ops`:

| Role                     | Purpose                                                                        |
| ------------------------ | ------------------------------------------------------------------------------ |
| `anon`                   | Role of a request to PostgREST without a token, with no application table access. From outside the cluster, a request without a token gets `403 RBAC: access denied` from Istio and never reaches this role. The [configuration call](proxy.md#table-settings) of the proxy uses it. |
| `dp_api`, `dp_policy`, `dp_console`, `dp_admin`, `dp_platform` | One role for each role of `rbac.json`. A token switches to the role of its `role` claim, and the rules decide what that role may do. Schema reach and row-level security policies limit management rows. |
| `serving`                | The login of the serving layer: PostgREST, the PgDog pool and the recovery Deployment (`auth.servingRole`). It is `NOINHERIT` and can switch to `anon` and to every `dp_*` role. |

[Roles](#roles) describes each role and why `ops` is a superuser.

The `migrate-db` Job installs `pg_data_proxy`, which creates the `data_proxy` schema. `data_proxy` is not in `PGRST_DB_SCHEMAS`, so these objects are not exposed as RPC endpoints. `postgrest.pre_request()` copies JWT claims into transaction-local PostgreSQL settings. `USAGE` on `data_proxy` does not grant application table access.

### Permission registry

The configuration below defines the permissions, roles and inheritance. mdBook includes it directly from `migrations/rbac.json`. A migration applies the file. To change a role, edit the file and add a migration that calls `rbac.apply` again, because Goose runs each file once.

```json
{{#include ../../migrations/rbac.json}}
```

### Check the roles at deploy time

Two checks keep `rbac.json` and the database in step. `db:lint:rbac` requires a new migration when `rbac.json` changes. `rbac.install` verifies the roles when a migration loads the rules.

It fails in three cases. A role is missing. A request role permits login or has superuser privileges.

The serving login belongs to a role that the file does not list. A role that left the file cannot keep its rights without a failed upgrade.

A permission that the SQL asks for and the file lacks ends as an HTTP 500 at run time.

Use `ops` for everything internal: scripts, migrations and maintenance. The roles of `rbac.json` are for users and tokens only. `ops` is a member of `rbac`, so `rbac.load()` gives it every permission and schema without a token. The `ops` login is not reachable from outside the cluster. No token role is a member of `rbac`.

### Rule tests

- The Python tests in `sync/tests/database/postgres/test_roles.py` call `rbac.apply()` on the real test server with the real `rbac.json`.
- They compare `rbac.can()` for every role and permission with a reference that the test computes itself. Hypothesis tests do the same for random rules files and random names.
- The end-to-end suite in `k6/scenarios/` tests the console APIs with real tokens in the `onboarding`, `access` and `operations` journeys on the k3d[^k3d] cluster. It does not run in CI, because it needs the cluster. Run it before you merge a change to a permission, a role, an access policy, a view or the console schema (`devenv shell -- nu scripts/cluster.nu k6 e2e`[^nushell][^k6]).

## Related pages

[Migrations](migrations.md), [SQL templates](sql.md)

[^devenv]: <https://devenv.sh/>
[^goose]: <https://github.com/pressly/goose>
[^k3d]: <https://k3d.io/>
[^k6]: <https://grafana.com/docs/k6/latest/>
[^mdbook]: <https://rust-lang.github.io/mdBook/>
[^nushell]: <https://www.nushell.sh/>
