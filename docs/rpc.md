# RPC reference

Management RPCs use PostgREST, not the public data endpoint. Send `Accept-Profile` for reads and `Content-Profile` for writes. The management profiles are `access`, `config`, `syncs` and `api`. The public data proxy refuses these profiles and `console`.

Data-schema RPCs use `/<project>/<schema>/rpc/<name>` through the public data proxy. The service checks project and schema scope for these calls. Row policies also protect table reads, change rows and approximate distinct counts.

## Endpoints

| Profile or scope | Method | Endpoint                     | Arguments                                                     | Result                                                                                    |
| ---------------- | ------ | ---------------------------- | ------------------------------------------------------------- | ----------------------------------------------------------------------------------------- |
| `config`         | GET    | `/rpc/current`               | Optional JSON `query`                                         | Project-grouped configuration within the token scope.                                     |
| `config`         | POST   | `/rpc/current`               | `document`, optional `preview`                                | `{preview, changes}`. Preview defaults to false. True validates without applying changes. |
| `config`         | GET    | `/rpc/rules`                 | None                                                          | Rows with `table` and `groups`, within the caller's scope.                                |
| `config`         | POST   | `/rpc/rules`                 | `table`, `groups`                                             | Replace the table's rules atomically. Empty groups removes every rule. Returns 204.       |
| `config`         | GET    | `/rpc/permissions`           | None                                                          | The caller's permission names.                                                            |
| `syncs`          | GET    | `/rpc/run`                   | Optional `id`, native result filters                          | Scoped sync execution rows. An exact ID still returns a list.                             |
| `syncs`          | POST   | `/rpc/run`                   | `action: "start"`, optional `schemas`, `tables`               | `{action, id}` with the new sync ID.                                                      |
| `syncs`          | POST   | `/rpc/run`                   | `action: "cancel"`, `id`                                      | `{action, id}` acknowledging cancellation.                                                |
| `syncs`          | POST   | `/rpc/run`                   | `action: "resume"`, `id`                                      | `{action, id}` acknowledging continuation of the existing execution.                      |
| `syncs`          | POST   | `/rpc/run`                   | `action: "retry"`, `id`                                       | `{action, id}` with a new sync ID for the old run's schemas that the token still reaches. |
| `syncs`          | GET    | `/rpc/schedule`              | Optional `name`, native result filters                        | Scoped schedule rows. An exact name still returns a list.                                 |
| `syncs`          | POST   | `/rpc/schedule`              | `action: "set"`, `name`, `cron`                               | `{action, name}` acknowledging the queued cron change.                                    |
| `syncs`          | POST   | `/rpc/schedule`              | `action: "pause"`, `name`                                     | `{action, name}` acknowledging the pause.                                                 |
| `syncs`          | POST   | `/rpc/schedule`              | `action: "resume"`, `name`                                    | `{action, name}` acknowledging continuation.                                              |
| `api`            | GET    | `/rpc/files`                 | `schema`, `table`                                             | Rows with `path`, `size_bytes` and `delete_file`, after access and encryption checks.     |
| Data schema      | GET    | `/rpc/snapshot`              | None                                                          | Current DuckLake snapshot ID, or null when no catalog attaches. Checks schema scope.      |
| Data schema      | GET    | `/rpc/changes`               | `table`, `start`, optional `end`                              | Changes between inclusive retained snapshot bounds. Requires `read_ducklake`.             |
| Data schema      | GET    | `/rpc/approx_count_distinct` | `schema`, `table`, `column`, optional `group_by`, `precision`, JSONB `filter` | JSON rows with group keys and `approx_count_distinct`.                                    |

Rules and sync table selections use the configured source table name, such as `project.dataset.orders`. Data-schema RPCs use the short served table name, such as `orders`.

File listing accepts either table name and requires the physical schema name, such as `sales__orders`. Scope checks use project-qualified paths, such as `sales.orders` or `sales.orders.participants`.

PostgREST also permits POST calls to read functions. GET never changes state. Mutation commands require an explicit action where the table lists one. Unknown actions, missing values and irrelevant arguments fail.

## Shared serving RPCs

Call `snapshot`, `changes` and `approx_count_distinct` under the same project and schema path as table requests. The service checks the token scope for every call.

`approx_count_distinct` requires the physical `schema`, short `table` name and `column`. Optional arguments are `group_by`, `precision` and `filter`.
Precision defaults to 14 and ranges from 4 to 21. The function authorizes the explicit schema independently of HTTP routing headers.

Each JSON result contains the group keys and `approx_count_distinct`. Counts are estimates, not exact totals. An empty row policy returns zero without a backend call.
A denied schema raises SQLSTATE `42501` before catalog lookup. Authenticated callers receive HTTP 403.

A backend without approximate-count support raises SQLSTATE `0A000` (`feature_not_supported`).

```bash
curl --silent --show-error --fail \
  --oauth2-bearer "$TOKEN" \
  --url-query 'schema=myproject__my_schema' \
  --url-query 'table=orders' \
  --url-query 'column=customer_id' \
  --url-query 'filter=[{"column":"status","op":"eq","value":"paid"},{"column":"age","op":"gt","value":30}]' \
  "$BASE_URL/myproject/my_schema/rpc/approx_count_distinct" | jq .
```

The filter is a JSONB array. Every term contains exactly `column`, `op` and `value`. Terms combine with AND.
Operators are `eq`, `neq`, `lt`, `lte`, `gt`, `gte`, `like`, `ilike`, `in` and `is`.
Use a JSON array for `in`. Use JSON null or a boolean for `is`.

Strings contain literal data, including commas, dots and quotes. LIKE uses SQL `%` and `_` wildcards. An asterisk remains literal.

Numbers accept JSON numbers or numeric strings. Quote large integers to preserve their precision in JavaScript clients.
Unknown fields, columns, operators and invalid typed values fail. Collation and source representations must permit exact backend evaluation.

The same function works through direct SQL with explicit arguments.
The extension also provides a PostgreSQL aggregate for queries against foreign tables. PostgREST exposes it from the configured `api` schema without a core HTTP adapter.

`snapshot` checks schema reach and does not require `read_ducklake`. It returns a catalog version, not historical table rows.

`changes` requires `read_ducklake` and applies the current row policy to historical rows. Its result fields are `change_snapshot_id`, `change_row_id`, `change_type` and `data`. An unknown or expired snapshot ID returns 404. See [Change feed](using.md#ducklake-change-feed).

## Configuration

Use `/rpc/current` on internal PostgREST with the `config` profile. GET reads the configuration. POST imports a document or checks what an import would change.

Each schema object requires a root `connection` field, such as `"connection": "test"`. Schema objects do not accept `source` or `settings`.
Read available deployment names and adapter types through GET `/connections?select=name,type` with `Accept-Profile: config`.
Request roles cannot change `config.connections`. Settings and credentials remain outside configuration documents.
See the [schema example](security.md#configure-through-the-api) and [named connections](k8s.md#named-connections).

### Read the configuration

Send GET `/rpc/current` with `Accept-Profile: config` and a token with `read_config`.
The response contains only projects and schemas that your token can access.

To narrow the result, send a `query` parameter containing a JSON object:

| Field     | Meaning                             | Example    |
| --------- | ----------------------------------- | ---------- |
| `project` | Return only this project.           | `"sales"`  |
| `schema`  | Return only this short schema name. | `"orders"` |

```json
{
  "project": "sales",
  "schema": "orders"
}
```

Filters never expand your access. The proxy's restricted configuration projection is an [internal interface](internals/proxy.md#configuration-query-options).

### Import or preview a document

Send POST `/rpc/current` with `Content-Profile: config` and a JSON body:

| Field      | Meaning                                                                              |
| ---------- | ------------------------------------------------------------------------------------ |
| `document` | Required configuration object, grouped under `projects`.                             |
| `preview`  | `true` checks the import without saving it. `false` applies it. Defaults to `false`. |

Your role needs `import_config` and permission to create or change each item. Your token must also cover the projects and schemas in the request. Preview requires the same permissions as an actual import.

Start with `preview: true`. Preview does not save configuration changes, add audit entries or queue background work.

For example, preview adding an empty project named `sales`:

```json
{
  "document": {
    "projects": {
      "sales": {
        "schemas": {}
      }
    }
  },
  "preview": true
}
```

To apply the document, send it again with `preview: false` or omit `preview`.

Imports create or update the items in the document. They do not delete projects, schemas or tables that you omit. They can replace row rules for tables in the document.

### Read the reply

If `sales` does not exist and your role can create it, the preview reply is:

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

This means the import would create project `sales`, but preview saves nothing. If the project already exists, this request returns an empty `changes` list.

| Reply field | Meaning                                                                       |
| ----------- | ----------------------------------------------------------------------------- |
| `preview`   | Whether the request only checked the import (`true`) or applied it (`false`). |
| `changes`   | List of affected items. It can include items with action `unchanged`.         |

Each item in `changes` has these fields:

| Field         | Meaning                                                                                                       |
| ------------- | ------------------------------------------------------------------------------------------------------------- |
| `object`      | Item type: `projects`, `schemas`, `tables` or `rls` (row rules).                                              |
| `schema_name` | Physical schema name, such as `sales__orders`. Empty for a project because it does not belong to one schema.  |
| `key`         | Identifier of the affected item. In this example, `sales` identifies the project.                             |
| `action`      | `insert` creates an item, `update` changes it, `delete` removes it and `unchanged` reports no content change. |

The console's `GET /console/config/export` downloads the current configuration as `data-proxy-config.json` using the signed-in user's access.

## Execution and schedule commands

Start needs `start_sync`. Cancel, resume and retry need `control_sync`. Retry also needs `start_sync`. Schedule commands need `control_sync`. Every command keeps its scope and workflow-state checks.

Control commands execute asynchronously. Acknowledgement does not mean completion. Reads can use a standby, so a new execution can briefly return no row before the standby replays its commit. Poll GET `/rpc/run?id=<id>` or GET `/rpc/schedule?name=<name>` for the resulting state.

Use native PostgREST result filters, ordering, selection and pagination on these reads. For example, GET `/rpc/run?status=eq.SUCCESS&order=created_at.desc&limit=20`. Use `Prefer: count=exact` for totals. The `id` and `name` arguments accept exact values, not `eq.` filter expressions.

The `/runs` and `/schedules` views are read-only.

## Table reads

Read table endpoints and use native aggregate selects for data queries. Use the [count modes](using.md#counts) for pagination totals.

File listing uses the checked management endpoint in the table above. It requires `read_files`, which grants schema-scoped file access rather than row-filtered access.
