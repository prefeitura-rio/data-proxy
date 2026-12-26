# Changes

This page explains how the console records each change of the configuration, and how it previews an import before it applies it.

## History of the configuration

`config.audit` records every insert, update and delete in `projects`, `schemas`, `tables` and `rls`. The audit of a project has an empty schema name, and its key is the name of the project. A row contains the time, the user name, the schema, the key and the old and the new row. The trigger `record_change` writes it, and nobody else can. The database refuses an update, a delete and a truncate of the history, also for the owner of the table, as it does for `access.audit`. Nothing prunes the history, so it grows without a limit.

A token with `read_config` reads the rows of the schemas in its claim, and the Config tab shows them.

The history does not record a rule that the database deletes together with its table. The history row of the table delete already shows the change.

## Import preview

POST `/rpc/current` with `preview: true` runs the configuration import in a sub-transaction. It reads only the audit rows of that call and rolls the import back. Concurrent edits do not enter its change list.

The `changes` array contains one entry for each project, schema, table and rule with the action `insert`, `update`, `delete` or `unchanged`. A token needs `import_config`.

The Config tab shows the preview before it imports. The import applies only after you choose Apply import.
