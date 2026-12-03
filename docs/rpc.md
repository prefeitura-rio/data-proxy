# RPC reference

Management RPCs use internal PostgREST. Send `Accept-Profile` for reads and `Content-Profile` for writes. The profiles are `config` and `console`. The public data proxy refuses both profiles.

Data-schema RPCs use `/<project>/<schema>/rpc/<name>` through the public data proxy. Keep `hll` as the approximate distinct-count operation.

## Endpoints

| Profile or scope | Method | Endpoint           | Arguments                                       | Result                                                                              |
| ---------------- | ------ | ------------------ | ----------------------------------------------- | ----------------------------------------------------------------------------------- |
| `config`         | GET    | `/rpc/config`      | Optional JSON `query`                           | Scoped project-grouped configuration, or the explicit proxy projection.             |
| `config`         | POST   | `/rpc/config`      | `document`, optional `preview`                  | `{preview, changes}`. Omitted or false applies the import. True previews it.        |
| `config`         | GET    | `/rpc/rules`       | None                                            | Rows with `table` and `groups`, within the caller's scope.                          |
| `config`         | POST   | `/rpc/rules`       | `table`, `groups`                               | Atomically replace the table's rules. Empty groups removes every rule. Returns 204. |
| `console`        | GET    | `/rpc/sync`        | Optional `id`, native result filters            | Scoped sync execution rows. An exact ID still returns a list.                       |
| `console`        | POST   | `/rpc/sync`        | `action: "start"`, optional `schemas`, `tables` | `{action, id}` with the new sync ID.                                                |
| `console`        | POST   | `/rpc/sync`        | `action: "cancel"`, `id`                        | `{action, id}` acknowledging cancellation.                                          |
| `console`        | POST   | `/rpc/sync`        | `action: "resume"`, `id`                        | `{action, id}` acknowledging continuation of the existing execution.                |
| `console`        | POST   | `/rpc/sync`        | `action: "retry"`, `id`                         | `{action, id}` with a new sync ID and the old execution's scope.                    |
| `console`        | GET    | `/rpc/schedule`    | Optional `name`, native result filters          | Scoped schedule rows. An exact name still returns a list.                           |
| `console`        | POST   | `/rpc/schedule`    | `action: "set"`, `name`, `cron`                 | `{action, name}` acknowledging the queued cron change.                                     |
| `console`        | POST   | `/rpc/schedule`    | `action: "pause"`, `name`                       | `{action, name}` acknowledging the pause.                                           |
| `console`        | POST   | `/rpc/schedule`    | `action: "resume"`, `name`                      | `{action, name}` acknowledging continuation.                                        |
| `console`        | GET    | `/rpc/permissions` | None                                            | The caller's permission names.                                                      |
| `console`        | GET    | `/rpc/files`       | `schema`, `table`                               | Paths, sizes and delete-file paths after authorization and encryption checks.       |
| Data schema      | GET    | `/rpc/snapshot`    | None                                            | Current DuckLake snapshot ID.                                                       |
| Data schema      | GET    | `/rpc/agg`         | `table`                                         | Aggregate JSON using the request context that the proxy prepares.                   |
| Data schema      | GET    | `/rpc/hll`         | `table`, `column`, optional `group_by`, `lg_k`  | Approximate distinct counts.                                                        |
| Data schema      | GET    | `/rpc/changes`     | `table`, `start`, optional `end`                | Changes between inclusive snapshot bounds. Existing response fields stay unchanged. |

Rules and console files use the configured source table name, such as `project.dataset.orders`. Data-schema RPCs use the short served table name, such as `orders`.

PostgREST also permits POST calls to read functions. GET never changes state. Mutation commands require an explicit action where the table lists one. Unknown actions, missing values and irrelevant arguments fail.

## Configuration

The JSON query accepts `view`, `project` and `schema`, each as a string. The default view is `full`. The schema filter uses a short name. Filters never expand the caller's scope. See [the configuration resource](using.md#one-configuration-resource).

Only `query={"view":"proxy"}` permits anonymous reads. It accepts no project or schema filters and returns only existing cache settings and cache-isolation metadata. Full reads require `read_config`.

Imports and previews share validation and the `import_config` permission. Their row writes also need the existing configuration permissions and scope. The `changes` array includes project, schema, table and row-rule changes. Preview leaves configuration rows, audit rows and queued workflows unchanged. PostgreSQL identity sequences can still advance during rollback, so audit IDs can have gaps.

```json
{
  "document": { "projects": { "sales": { "schemas": {} } } },
  "preview": true
}
```

The reply has this shape:

```json
{
  "preview": true,
  "changes": [
    {
      "object": "projects",
      "schema_name": "",
      "key": "sales",
      "action": "insert"
    }
  ]
}
```

`GET /console/config/export` remains the authenticated browser download. It requests GET `/rpc/config` with the user's token and downloads `sync.json`.

## Execution and schedule commands

Start needs `start_sync`. Cancel, resume and retry need `control_sync`. Retry also needs `start_sync`. Schedule commands need `control_sync`. Every command keeps its scope and workflow-state checks.

DBOS processes control commands asynchronously. Acknowledgement does not mean completion. Reads can use a standby, so a new execution can briefly return no row before the standby replays its commit. Poll GET `/rpc/sync?id=<id>` or GET `/rpc/schedule?name=<name>` for the resulting state.

Use native PostgREST result filters, ordering, selection and pagination on these reads. For example, GET `/rpc/sync?status=eq.SUCCESS&order=created_at.desc&limit=20`. Use `Prefer: count=exact` for totals. The `id` and `name` arguments accept exact values, not `eq.` filter expressions.

Existing `/runs` and `/schedules` views remain read-only. Their internal row shapes, browser routes and DBOS workflow names do not change.

## Migration

The migration chain removes the command RPC names `start_sync`, `cancel_run`, `resume_run`, `retry_run`, `pause_schedule`, `resume_schedule` and `set_schedule`. It also removes `import_preview`, `replace_rls` and `table_files`. Their old HTTP paths return 404.

Update configuration preview callers to POST `/rpc/config` with `preview: true`. Applied imports now return JSON with status 200, rather than an empty 204. Rule-list rows use `table` instead of `table_name`. The file-list arguments are `schema` and `table`. The change-feed arguments are `start` and `end`.

Deploy the migration and updated callers together during a maintenance window. After the migration commits, run `SELECT data_proxy.reload_postgrest();` with the database owner. This waits for standby replay and refreshes the schema cache, even when the served schema names do not change. The migration updates existing generated change-feed wrappers. Later sync runs generate the same signatures.

Implementation helpers live in the unserved `data_proxy` schema. This includes access-scope checks, import helpers and workflow guards. Generated `/<project>/<schema>/rpc/<table>_fn` backing functions remain unchanged. They support table views and are not the stable client interface. The data-schema `files` helper remains unavailable to normal request roles. Use the checked console files endpoint instead.
