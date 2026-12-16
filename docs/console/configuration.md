# Configuration

This page lists the configuration tables that the console edits. It also says what happens when you remove a table or a schema, and which endpoint gives the configuration to the engine and the proxy.

## Configuration tables

The sync configuration is data in four tables of the `config` schema. The end-to-end suite tests the rules.

| Table | Contains |
| --- | --- |
| `projects` | One row per project: `name`. A project has schemas. |
| `schemas` | One row per synced schema: `project`, `short_name`, `name`, `source`, `settings`, `claim`, `encrypted`. |
| `tables` | One row per source table: `name`, its `schema`, `strategy`, `n`, `backends`, `cache_ttl`, `partitioning`, `sort`. |
| `rls` | The rules of a table: each rule has one condition or more, and all must match. Use GET and POST `/rpc/rules`. |

Every row records `updated_at` and `updated_by`. The database sets both. The name comes from the `preferred_username` claim of the token, then from `sub`.

Constraints replace a validation step:

- A project name uses lowercase letters and digits. The project `default` always exists. A project with schemas can't be deleted. A new name follows [the name rules](../terraform.md#names).
- A schema has one project. Its `name` is the physical name that the sync, the proxy and the roles use: `<project>__<short_name>`, also in `default`.
- A physical name uses lowercase letters, digits and underscores, and it starts with a letter. It has at most 56 characters, so that the role name `schema_<name>` fits in 63. Two schemas can't share one.
- A schema can't change its project or its short name. Delete it and add it again to rename it.
- A table name is unique in the whole configuration, and unique in its schema by its last part.
- `n` needs the `partitioned` strategy and a positive value.
- `backends` selects read sources independently of the schema ingestion `source`. The configuration rejects `fallback`.
- A backend entry with `coverage: "synced"` uses published synced coverage. The remaining entries serve uncovered selections.
- A table needs a schema that exists, and an `rls` rule needs a schema with a `claim`.
- A schema can't lose its `claim` while one of its tables has a rule.

Column mappings also accept typed range grants in the access policy. See [range grants](../security/ranges.md).

The engine checks the rules of a source, such as the form of a table name, when a sync run starts.

Two read-only views compare the configuration with the system. `health` shows, for each schema, whether the PostgreSQL schema exists and how many views it has. `synced` shows, for each table, whether a sync committed its state, with the signature and the number of partitions.

## Remove a table or a schema

Deleting a row in `tables` or `schemas` destroys the data of that table or schema, so `delete_config` is a destructive permission. The database asks for no confirmation, and the console asks the user first. A sync run for a schema that an editor removes during the run fails.

**A table.** A trigger on `tables` queues the workflow `cleanup_tables` when none waits. The sync worker runs it. For each schema, the workflow drops the DuckLake tables that the configuration no longer lists and deletes their data files in S3. It also deletes the state and the errors of those tables. The daily `maintenance` Job drops the views. Every step can run again, and DuckLake maintenance deletes the orphan files of a stopped run.

**A schema.** A trigger on `schemas` queues the workflow `provision_schemas` when none waits. The queue runs one workflow at a time, so a change during a sync run gets the next sync run. The sync worker creates a Job from the suspended `provision` CronJob ([Initialization](../operations/initialization.md#run-a-job-on-demand)). The Job makes the database match the configuration. Every sync run does the same at its start, so a lost event heals.

- **Add:** the Job creates the role that reads the metadata, then the PostgreSQL schema, adds it to `pgrst.db_schemas` and tells PostgREST to reload. It takes seconds.
- **Remove:** the Job stops serving the schema and purges the files in S3. It drops the metadata schema in the catalog database. It deletes the state, the errors and the scope of its tables. It drops the schema of the database last, so the next sync run finds an unfinished removal. Every step can run again.

## The configuration endpoint

`GET /rpc/current` returns the whole configuration in the shape of `sync.json`. A token with `read_config` gets the schemas of its claim. The engine reads this document. Send `Accept-Profile: config` for configuration reads and `Content-Profile: config` for writes.

`config.current()` builds it from the tables with `schemas.export()`, and `POST /rpc/current` imports with `schemas.import()`. The schema `schemas` holds the whole-document import and export. PostgREST does not serve it, so none of its four functions (`export`, `import`, `parse`, `rename`) is a route. The request role runs the first three through `config.current`, and only the owner runs `rename`. Queries can restrict its projects and schemas without widening the caller's scope. It omits optional null values. There is no `claim` without a claim or `rls` without rules. The default DuckLake-only backend list needs no explicit export field. The tables are sorted by name, and the rules keep their order.

A new setup can load an existing file. A token with `import_config`, `edit_config` and `delete_config` calls `POST /rpc/current` with `{"document": <sync.json>}`. The function inserts or updates the schemas and tables of the document, and it replaces the rules of each table in the document. It never deletes a schema or a table, and it never moves a table to another schema. The call is one transaction, so a row the constraints refuse leaves nothing behind. The scenario "The exported document imports again" in `console/ui/tests/features/config.feature` exports the document, previews it with no change and applies it.

The console export and the engine use the same `GET /rpc/current` document. It groups schemas by project and includes empty projects. The engine resolves physical schema names when it reads the document.

One limit: the export drops a `null` value inside the `settings` of a source, because the export removes every `null` of the document.

The proxy requests `GET /rpc/current` with `query={"view":"proxy"}`. This restricted document contains table cache settings, policy revision and cache-sharing scopes. Only this explicit proxy query permits anonymous reads, and the proxy refuses the `config`, `console` and `access` profiles from outside, so only the cluster can call it.

A trigger on `schemas`, `tables` and `rls` queues a `reload_proxy` workflow after every statement. A change queues a reload only when none waits. A burst of edits therefore shares one reload. A change during a sync run queues the next one, and an editor never sees an error from it. The sync worker then sends a reload request to every proxy pod ([Table settings](../proxy/reload.md)).
