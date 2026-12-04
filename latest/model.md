# Data model

This page shows the tables that Data Proxy owns. Each diagram has every column of its tables. A line joins a column to the column that it references. The crow's foot marks the table that has the reference.

A line is a foreign key or an additional relationship from the `application` section of `docs/.tbls.yaml`. The diagrams show no views and no functions. See [Database Schema](database.md) for those.

`devenv --profile console tasks run docs:diagrams` writes two database diagrams to `docs/diagrams/` from the running local console databases. This page includes those files through mdBook, without a second copy of their source. The generator leaves this page unchanged. Run it after a schema change. See [Development](dev/index.md).

## Application database

The application database `data-proxy` has four groups of tables.

```mermaid
%% Application database tables
erDiagram

"config.schemas" }o--|| "config.projects" : ""
"config.tables" }o--|| "config.schemas" : ""
"config.rls" }o--|| "config.tables" : ""
"data_proxy.scope" }o--|| "config.schemas" : ""
"config.audit" }o--|| "config.schemas" : ""

"data_proxy.state" {
  text table_name
  jsonb state
}
"data_proxy.errors" {
  bigint id
  text reason
  jsonb fields
  timestamp_with_time_zone recorded_at
}
"data_proxy.scope" {
  text workflow_id
  text run_id
  text schema_name
  text table_name
}
"rbac.revision" {
  boolean singleton
  bigint value
}
"rbac.roles" {
  text name
  text__ permissions
  text wrapped
}
"config.schemas" {
  text name
  text source
  jsonb settings
  text claim
  boolean encrypted
  timestamp_with_time_zone updated_at
  text updated_by
  text project
  text short_name
}
"config.tables" {
  text name
  text schema
  text strategy
  integer n
  boolean fallback
  integer cache_ttl
  jsonb partitioning
  text__ sort
  timestamp_with_time_zone updated_at
  text updated_by
}
"config.rls" {
  bigint id
  text table_name
  text column_name
  text unit_type
  timestamp_with_time_zone updated_at
  text updated_by
  integer rule_group
  integer sort_order
}
"config.audit" {
  bigint id
  timestamp_with_time_zone changed_at
  text changed_by
  text action
  text object
  text schema_name
  text key
  jsonb old_row
  jsonb new_row
}
"config.projects" {
  text name
  timestamp_with_time_zone updated_at
  text updated_by
}
"access.policy" {
  text subject
  ltree scope
  text unit_type
  text unit_id
  jsonb range
}
"access.log" {
  text subject
  ltree scope
  text unit_type
  text unit_id
  text action
  timestamp_with_time_zone changed_at
  jsonb range
}
"data_proxy.meta" {
  text schema_name
  text table_name
  text source_table
  text scope_path
  text claim_setting
  text data_path
  text view
  bigint max_rows
  jsonb columns
  jsonb rls_mappings
  jsonb fallbacks
}
```

- **Configuration (`config`):** `projects`, `schemas`, `tables` and `rls` store the sync configuration. A table belongs to one schema, and a row policy rule (`rls`) belongs to one table. The name of a schema is `<project>__<schema>`. `audit` records every change of these four tables, and nobody can change or delete a row of it. The schema `console` keeps the views and the functions of the sync runs and their schedules. See [Configuration](console/configuration.md) and [Changes](console/changes.md).
- **Engine (`data_proxy`):** `state` has the state of each synced table as JSON. `meta` stores routing metadata, columns and row-rule mappings for generated data views. `errors` has the engine errors. `scope` links a workflow to the schemas and tables that a sync run covers. The console views use it to show a user only the sync runs of its own schemas.
- **Rules (`rbac`):** `roles` has the permissions of each role, filled from `rbac.toml`. `revision` is a single row with a counter. The proxy reads the counter to find a change of the rules.
- **Access policy (`access`):** `policy` has exact-unit and typed-range grants for subjects, in scopes of one `ltree` column. `log` records each change. A trigger writes the log. See [Authorization](security/authorization.md).

The `data_proxy` and `config` tables do not reference each other with foreign keys. `scope.schema_name` and `audit.schema_name` carry the name of a schema, and nothing enforces it.

## Catalog database

Data Proxy owns `signer.keys` in the `ducklake` database. It stores one storage access key and sealed secret for each schema.

```mermaid
%% Catalog database application tables
erDiagram


"signer.keys" {
  text schema_name
  text access_key
  text secret_sealed
  timestamp_with_time_zone created_at
}
```

The console reads these keys to sign file links. See [Query tab](console/query.md).

## External dependencies

DBOS owns the workflow tables. Data Proxy starts workflows through `dbos.enqueue_workflow()` and controls them through the DBOS SDK. The owned `data_proxy.scope` table links workflow identifiers to the schemas and tables of a sync run. See [Control a run and a schedule](console/runs.md).

DuckLake owns its catalog metadata. Data Proxy reads selected metadata for file access, sorting and partitioning, but the diagrams omit that internal schema. See [DuckLake storage](database.md#ducklake-storage).
