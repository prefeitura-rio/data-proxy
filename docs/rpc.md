# RPC reference

Management RPCs use internal PostgREST. Send `Accept-Profile` for reads and `Content-Profile` for writes. The profiles are `config`, `syncs` and `api`. The profile `console` stays for one release as a wrapper of `health`, `synced` and `permissions`. The public data proxy refuses both profiles.

Data-schema RPCs use `/<project>/<schema>/rpc/<name>` through the public data proxy. The foreign-table cutover removes `agg`, `hll` and per-table backing RPCs.
Use `/rpc/approx_count_distinct` for policy-filtered approximate distinct counts.
See the [breaking-change table](proxy/pushdown.md#breaking-changes) and [operator runbook](operations/plugin-rollout.md) before upgrading.

## Endpoints

| Profile or scope | Method | Endpoint           | Arguments                                       | Result                                                                              |
| ---------------- | ------ | ------------------ | ----------------------------------------------- | ----------------------------------------------------------------------------------- |
| `config`         | GET    | `/rpc/current`     | Optional JSON `query`                           | Scoped project-grouped configuration, or the explicit proxy projection.             |
| `config`         | POST   | `/rpc/current`     | `document`, optional `preview`                  | `{preview, changes}`. Omitted or false applies the import. True previews it.        |
| `config`         | GET    | `/rpc/rules`       | None                                            | Rows with `table` and `groups`, within the caller's scope.                          |
| `config`         | POST   | `/rpc/rules`       | `table`, `groups`                               | Atomically replace the table's rules. Empty groups removes every rule. Returns 204. |
| `syncs`          | GET    | `/rpc/run`        | Optional `id`, native result filters            | Scoped sync execution rows. An exact ID still returns a list.                       |
| `syncs`          | POST   | `/rpc/run`        | `action: "start"`, optional `schemas`, `tables` | `{action, id}` with the new sync ID.                                                |
| `syncs`          | POST   | `/rpc/run`        | `action: "cancel"`, `id`                        | `{action, id}` acknowledging cancellation.                                          |
| `syncs`          | POST   | `/rpc/run`        | `action: "resume"`, `id`                        | `{action, id}` acknowledging continuation of the existing execution.                |
| `syncs`          | POST   | `/rpc/run`        | `action: "retry"`, `id`                         | `{action, id}` with a new sync ID and the old execution's scope.                    |
| `syncs`          | GET    | `/rpc/schedule`    | Optional `name`, native result filters          | Scoped schedule rows. An exact name still returns a list.                           |
| `syncs`          | POST   | `/rpc/schedule`    | `action: "set"`, `name`, `cron`                 | `{action, name}` acknowledging the queued cron change.                                     |
| `syncs`          | POST   | `/rpc/schedule`    | `action: "pause"`, `name`                       | `{action, name}` acknowledging the pause.                                           |
| `syncs`          | POST   | `/rpc/schedule`    | `action: "resume"`, `name`                      | `{action, name}` acknowledging continuation.                                        |
| `config`         | GET    | `/rpc/permissions` | None                                            | The caller's permission names.                                                      |
| `api`            | GET    | `/rpc/files`       | `schema`, `table`                               | Paths, sizes and delete-file paths after authorization and encryption checks.       |
| Data schema      | GET    | `/rpc/snapshot`    | None                                            | Current DuckLake snapshot ID.                                                       |
| Data schema      | GET    | `/rpc/changes`     | `table`, `start`, optional `end`                | Changes between inclusive snapshot bounds. Existing response fields stay unchanged. |

Rules and console files use the configured source table name, such as `project.dataset.orders`. Data-schema RPCs use the short served table name, such as `orders`.

PostgREST also permits POST calls to read functions. GET never changes state. Mutation commands require an explicit action where the table lists one. Unknown actions, missing values and irrelevant arguments fail.

## Shared serving RPCs

The proxy routes `snapshot`, `changes` and `approx_count_distinct` to the `api` profile.
It sets `X-Data-Proxy-Schema` from the checked project/schema path and discards any client copy.
Schema context never replaces token authorization. Cache generations and cache identity retain the physical data schema.
The public `snapshot` route calls `api.current_snapshot`.

`approx_count_distinct` accepts `table`, `column`, optional `group_by`, optional `precision` and optional `filter`.
Precision defaults to 14 and ranges from 4 to 21. DuckDB datasketches uses that register precision.
Each JSON result contains the group keys and `approx_count_distinct`. Counts are estimates, not exact totals.
Every selected backend must declare `approx_count_distinct`; otherwise the core raises `PT409`. A denied ungrouped request returns zero without a backend call.

```text
/project/schema/rpc/approx_count_distinct?table=orders&column=customer_id&filter=status.eq.paid,age.gt.30
```

The filter parser accepts AND-separated `column.operator.value` terms.
Operators include `eq`, `neq`, `lt`, `lte`, `gt`, `gte`, `like`, `ilike`, `in` and `is`.
IN uses parentheses. Quoted values protect commas and dots. LIKE accepts `*` as a wildcard alias.
PostgreSQL input functions check typed values. Unknown columns, operators and malformed values fail instead of becoming SQL.
Collation and source representations must permit exact backend evaluation.

`api.current_snapshot` and `api.changes` belong to the DuckDB extension, not the core.
Changes retain the `read_ducklake` permission and apply the current row policy to each historical row.
Neither shared RPC creates a DuckDB view or a per-table SQL function.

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

`GET /console/config/export` remains the authenticated browser download. It requests GET `/rpc/current` with the user's token and downloads `sync.json`.

## Execution and schedule commands

Start needs `start_sync`. Cancel, resume and retry need `control_sync`. Retry also needs `start_sync`. Schedule commands need `control_sync`. Every command keeps its scope and workflow-state checks.

DBOS processes control commands asynchronously. Acknowledgement does not mean completion. Reads can use a standby, so a new execution can briefly return no row before the standby replays its commit. Poll GET `/rpc/run?id=<id>` or GET `/rpc/schedule?name=<name>` for the resulting state.

Use native PostgREST result filters, ordering, selection and pagination on these reads. For example, GET `/rpc/run?status=eq.SUCCESS&order=created_at.desc&limit=20`. Use `Prefer: count=exact` for totals. The `id` and `name` arguments accept exact values, not `eq.` filter expressions.

Existing `/runs` and `/schedules` views remain read-only. Their internal row shapes, browser routes and DBOS workflow names do not change.

## Internal helpers

Implementation helpers live in the unserved `data_proxy` schema. This includes access-scope checks, import helpers and workflow guards. Generated `/<project>/<schema>/rpc/<table>_fn` backing functions no longer exist. Read foreign tables through their table endpoints. Use native aggregate selects instead of `/rpc/agg`. Planned and estimated counts now follow [native count semantics](proxy/pushdown.md#counts). The data-schema `files` helper remains unavailable to normal request roles. Use the checked console files endpoint instead.
