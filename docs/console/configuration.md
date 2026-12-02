# Configuration

This page lists the configuration tables that the console edits. It also says what happens when you remove a table or a schema, and which endpoint gives the configuration to the engine and the proxy.

## Configuration tables

The sync configuration is data in three tables of the `console` schema. The migrations create them, and the end-to-end suite tests the rules.

| Table | Contains |
| --- | --- |
| `projects` | One row per project: `name`. A project has schemas. |
| `schemas` | One row per synced schema: `project`, `short_name`, `name`, `source`, `settings`, `claim`, `encrypted`. |
| `tables` | One row per source table: `name`, its `schema`, `strategy`, `n`, `fallback`, `cache_ttl`, `partitioning`, `sort`. |
| `rls` | The rules of a table: each rule holds one condition or more, and all must match. Use `rules()` and `replace_rls()`. |

Every row records `updated_at` and `updated_by`. The database sets both. The name comes from the `preferred_username` claim of the token, then from `sub`.

Constraints replace a validation step:

- A project name uses lowercase letters and digits. The project `default` always exists. A project with schemas can't be deleted.
- A schema has one project. Its `name` is the physical name that the sync, the proxy, S3 and the roles use: `<project>_<short_name>`, or `<short_name>` in `default`.
- A physical name uses lowercase letters, digits and underscores, and it starts with a letter. It has at most 56 characters, so that the role name `schema_<name>` fits in 63. Two schemas can't share one.
- A schema can't change its project or its short name. Delete it and add it again to rename it.
- A table name is unique in the whole configuration, and unique in its schema by its last part.
- `n` and `fallback` need the `partitioned` strategy, and `n` must be positive.
- A table needs a schema that exists, and an `rls` rule needs a schema with a `claim`.
- A schema can't lose its `claim` while one of its tables has a rule.
- A `claim` and the `unit_type` of a rule are plain words: letters, digits and underscores, with no digit first. The sync writes both into the SQL of the functions of a table.

The engine checks the rules of a source, such as the form of a table name, when a sync run starts.

Two read-only views compare the configuration with the system. `health` shows, for each schema, whether the PostgreSQL schema, its `access_policy` and its views exist. `synced` shows, for each table, whether a sync committed its state, with the signature and the number of partitions.

## Remove a table or a schema

Deleting a row in `tables` or `schemas` destroys the data of that table or schema, so `delete_config` is a destructive permission. The database asks for no confirmation, and the console asks the user first. A sync run for a schema that an editor removes during the run fails.

**A table.** A trigger on `tables` queues the workflow `cleanup_tables` when none waits. The sync worker runs it. For each schema, the workflow drops the DuckLake tables that the configuration no longer lists and deletes their data files in S3. It also deletes the state and the errors of those tables. The daily `maintenance` Job drops the views. Every step can run again, and DuckLake maintenance deletes the orphan files of a stopped run.

**A schema.** A trigger on `schemas` queues the workflow `provision_schemas` when none waits. The queue runs one workflow at a time, so a change during a sync run gets the next sync run. The sync worker creates a Job from the suspended `provision` CronJob ([Initialization](../operations/initialization.md#run-a-job-on-demand)). The Job makes the database match the configuration. Every sync run does the same at its start, so a lost event heals.

- **Add:** the Job creates the PostgreSQL schema with `access_policy` and `access_log`, adds it to `pgrst.db_schemas` and tells PostgREST to reload. It takes seconds.
- **Remove:** the Job stops serving the schema and purges the files in S3. It drops the metadata schema in the catalog database. It deletes the state, the errors and the scope of its tables. It drops the schema of the database last, so the next sync run finds an unfinished removal. Every step can run again.

## The configuration endpoint

`GET /rpc/sync_config` returns the whole configuration in the shape of `sync.json`. A token with `read_config` gets the schemas of its claim. The engine and the proxy read this one document.

`console.sync_config()` builds it from the tables. It omits every default value. There is no `claim` without a claim, no `rls` without rules and no `fallback` unless it's true. The tables are sorted by name, and the rules keep their order.

A new setup can load an existing file. A token with `import_config`, `edit_config` and `delete_config` calls `POST /rpc/import_config` with `{"document": <sync.json>}`. The function inserts or updates the schemas and tables of the document, and it replaces the rules of each table in the document. It never deletes a schema or a table, and it never moves a table to another schema. The call is one transaction, so a row the constraints refuse leaves nothing behind. The scenario "The exported document imports again" in `console/ui/tests/features/config.feature` exports the document, previews it with no change and applies it.

One limit: the export drops a `null` value inside the `settings` of a source, because the export removes every `null` of the document.

The proxy reads a smaller document, `console.config()`: the table names and their `cache_ttl`. The chart grants it to the anonymous role, and the proxy refuses the `console` profile from outside, so only the cluster can call it.

A trigger on `schemas`, `tables` and `rls` queues a `reload_proxy` workflow after every statement. A change queues a reload only when none waits. A burst of edits therefore shares one reload. A change during a sync run queues the next one, and an editor never sees an error from it. The sync worker then sends a reload request to every proxy pod ([Table settings](../proxy/reload.md)).

<!-- nav:start -->
---

[Previous: Control a run and a schedule](./runs.md) | [Next: Changes](./changes.md) | [Index](./index.md) | [Home](../index.md)
<!-- nav:end -->
