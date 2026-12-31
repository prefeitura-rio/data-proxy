# Console

Use the console to manage projects, source tables, access grants and sync runs.
Your permissions determine which pages and actions appear.

## Sign in

The console manages your session and refreshes it while possible. If refresh fails, sign in again.

Your permissions determine which pages and actions appear. The database checks every operation even when a button is hidden.

## Tabs

| Tab    | Use                                                     | Required permission |
| ------ | ------------------------------------------------------- | ------------------- |
| Sync   | Watch runs, inspect errors and control schedules.       | `read_sync`         |
| Config | Manage projects, schemas, source tables and row rules.  | `read_config`       |
| Access | Manage exact grants, interval grants and audit history. | `read_policy`       |
| Query  | Open notebooks over authorized files.                   | `read_files`        |

Actions can require additional [permissions](roles.md#permissions).

## Configuration and access

The Config page edits a row in a dialog:

- A project groups schemas and has a unique name.
- A schema selects a named `connection` and has a `claim` and `encrypted`.
- A table has a strategy, `n`, a cache TTL (time to live) and sort columns.
- The row rules of a table open in one dialog. A condition has a column and an attribute. A card needs all of its conditions. A panel explains the rules for one subject.

The deployment supplies the connection list. The console cannot create connections or edit their settings or credentials.
See [Named connections](k8s.md#named-connections) for deployment configuration.

The page does not edit `partitioning`. Change it with an import of the document.

The Access page supports exact grants and typed interval grants. See [Interval grants](intervals.md) for types, bounds and compatibility.

For exact grants:

- Write one value, or a list of ids separated by a comma or a new line. A space after the comma is optional, so `north,south` and `north, south` mean the same.
- The page writes one row for each id. The page skips duplicate rows and reports their count.
- The wildcard grant is the single pair `*` and `*`. A list cannot mix `*` with other ids.
- A list has at most 100 ids. The Edit dialog changes one row.

## Live data

The Sync tab and the page of a sync run reload their data at an interval that the user picks. The choices are off, 2, 5, 10, 30 and 60 seconds. The default is 5 seconds, and the choice stays in the browser. Run logs update continuously while a run is active.

The token of the user needs the claims that [Required JWT claims](tokens.md#required-jwt-claims) lists.

## Projects

A project groups schemas under one name. Each console session belongs to the token's single project. The Config tab shows that project, including when it has no schemas. The project `default` always exists, and no token deletes it.

### Add a project and a schema

- Obtain a token bound to the intended project, with the required configuration permissions.
- If that project does not exist, the creation form shows its fixed name. It cannot create another project.
- Add a schema with a short name and select a connection. The database builds the physical name `<project>__<short_name>`, also in `default`.
- A schema cannot change its project or short name. Delete it and create it again.
- Delete a project only when it has no schema. Use another project-bound token to administer a different project.

### Choose a project

The header shows the project that the page works in. A token that has one project sees it as a fixed label. A `dp_platform` token has the project `*`, and the header then shows a menu of every project that the operator can read. The first project is the default. The choice is in the address as `?project=crm`, so a link keeps it.

Every tab shows only the chosen project. Schemas appear by their short name, for example `dashboard_crm_whatsapp`. The Queues list shows shared system activity. The menu only narrows the view, and the database still decides what a token can read and change.

### Who reads what

The `project` claim selects one namespace. The `schemas` array grants short schema names inside it. `grant_all` reaches every schema inside the bound project, but never another project. Row grants still apply unless an explicit schema wildcard lifts them.

The [claims page](tokens.md#required-jwt-claims) defines the token format. A new schema needs a matching schema entry, a wildcard or project-bound administrative reach.

## Remove a table or a schema

Deleting a row in `tables` or `schemas` destroys the data of that table or schema, so `delete_config` is a destructive permission. The database asks for no confirmation, and the console asks the user first. A sync run for a schema that an editor removes during the run fails.

**A table.** Cleanup removes the table's stored copy, publication state and errors. It leaves the source table unchanged.

**A schema.** Cleanup removes its served tables, stored files, catalog metadata and access roles. Schema preparation also runs at the start of a sync, so a later run can complete an interrupted setup.

These actions run asynchronously. Read the [sync status](console.md#runs-and-schedules) and errors after changing configuration.

## History and imports

The Config tab shows who changed configuration and when. Read the old and new values before applying another edit.
Import preview lists the proposed changes without saving them. Choose Apply import to save the configuration.
See [configuration RPCs](rpc.md#configuration) for imports through the API.

## Runs and schedules

A user with `control_sync` can cancel a sync run, resume it and run it again, and pause or resume a schedule or change its cron.

The run and schedule resources check the action, its arguments, permissions and scope. See the [RPC reference](rpc.md).

Cancel, resume and schedule actions execute asynchronously. [Console layer](architecture.md#run-control) shows the control path. A sync run accepts an action only in the right status. The diagram shows the moves, and the table lists the rules:

```mermaid
{{#include diagrams/run-statuses.mmd}}
```

| Action    | RPC                    | Needs                           | Allowed statuses                                                  | Result                                                                                                      |
| --------- | ---------------------- | ------------------------------- | ----------------------------------------------------------------- | ----------------------------------------------------------------------------------------------------------- |
| Cancel    | `run`, action `cancel` | `control_sync`                  | `PENDING`, `ENQUEUED`, `DELAYED`                                  | Stops the sync run at the next step. A dump stops at its next partition.                                    |
| Resume    | `run`, action `resume` | `control_sync`                  | `CANCELLED`, `MAX_RECOVERY_ATTEMPTS_EXCEEDED`                     | Resumes the existing run when a worker becomes available.                                                   |
| Run again | `run`, action `retry`  | `control_sync` and `start_sync` | `SUCCESS`, `ERROR`, `CANCELLED`, `MAX_RECOVERY_ATTEMPTS_EXCEEDED` | Starts a new sync run through the start action, for the schemas of the old sync run that the token reaches. |

| Case                                | Answer |
| ----------------------------------- | ------ |
| The token lacks `control_sync`      | 403    |
| The sync run is in another status   | 409    |
| The token does not see the sync run | 404    |

### Schedules

Each schema has one schedule, named `sync-<schema>`. It starts a sync run for that schema only, at the cron of the schedule. A new schema gets the cron of `SYNC_SCHEDULE` (`0 2 * * *`). The service creates schedules for added schemas and removes schedules for deleted schemas. Schema identities cannot change after creation.

The Sync tab lists the schedules of the schemas in the claim. Its Edit dialog changes the cron, which accepts cron expressions and aliases such as `@daily`. The times are UTC. The schedule keeps its paused state and schema scope. There is no delete button, because every schema keeps one schedule. Pause the schedule to stop its runs.

A schedule does not backfill. The scheduler skips times that pass without a sync worker. Start a missed run from the Sync tab.

A schedule action needs the schema of the schedule in the `schemas` claim. A token without that schema gets 404, as for a sync run. The API acknowledges a queued change, not a completed schedule update. Invalid expressions fail the queued action and preserve the previous schedule, including its paused state. Check the workflow status and logs for asynchronous failures.

## Query and notebooks

The Query tab opens a Python notebook in your browser. Choose a project, a schema and tables, then use `await query(...)` in a cell.

```mermaid
{{#include diagrams/notebook-usage.mmd}}
```

Your role needs `read_files`. Notebook file access does not apply row filters. Use the data API when callers need row restrictions.

Keep the console open to refresh file links, which last five minutes. Sync tables without published files before querying them. Encrypted schemas do not support browser file queries.

See [notebook usage and file access](internals/console.md#notebook-usage-and-file-access) for query limits, export steps and errors.
